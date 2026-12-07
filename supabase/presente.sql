-- Página do presente (presente.handify.com.br)
--
-- Tudo aqui é NOVO: uma tabela e três funções. Nenhuma tabela ou função
-- existente é alterada. A página chama as funções pela chave pública (anon);
-- elas são SECURITY DEFINER e só fazem a operação estreita do presente.
--
-- Regra de liberação, copiada da área de membros:
--   * tem conta  -> matrícula no curso (insere só se não existir; nunca
--                   sobrescreve matrícula comprada)
--   * sem conta  -> token de ativação do curso. O cadastro e o link de
--                   ativação já consomem TODOS os tokens pendentes do e-mail,
--                   então o presente entra junto com a compra.
--   * compra estornada não ganha presente (mesma regra de compra_estornada).

create table if not exists public.gift_claims (
  email            text primary key,
  first_seen_at    timestamptz not null default now(),
  opened_at        timestamptz,
  granted_via      text,          -- 'matricula' | 'ja_tinha' | 'token' | 'token_existente'
  user_id          uuid,
  transaction_id   text,
  offer_clicked_at timestamptz
);

comment on table public.gift_claims is
  'Página do presente (presente.handify.com.br). Uma linha por e-mail comprador: quando viu a página (a oferta do anual vale 1h a partir daqui), quando abriu o presente e se clicou na oferta. Só as funções presente_* escrevem aqui.';

alter table public.gift_claims enable row level security;
-- Sem policies de propósito: ninguém lê ou escreve direto, só as funções.

-- Compra paga, não estornada, mais recente do e-mail.
create or replace function public.presente_compra(p_email text)
returns table (transacao text, nome text)
language sql
stable
security definer
set search_path to 'public'
as $$
  select
    coalesce(pe.payload->>'transaction_id', pe.payload->>'order_id') as transacao,
    pe.buyer_name as nome
  from public.payment_events pe
  where lower(pe.buyer_email) = lower(btrim(p_email))
    and pe.event_type in ('paid','approved','completed','confirmed','order_approved','subscription_renewed')
    and coalesce((pe.payload->>'test')::boolean, false) = false
    and coalesce(pe.payload->>'transaction_id', pe.payload->>'order_id') is not null
    and not public.compra_estornada(
      lower(btrim(p_email)),
      coalesce(pe.payload->>'transaction_id', pe.payload->>'order_id')
    )
  order by pe.created_at desc
  limit 1;
$$;

-- Conta da compradora: pelo e-mail, ou pela vinculação por telefone que o
-- webhook já fez (audit_log enrollment.linked_by_phone).
create or replace function public.presente_conta(p_email text)
returns uuid
language sql
stable
security definer
set search_path to 'public'
as $$
  select coalesce(
    (select p.id from public.profiles p where lower(p.email) = lower(btrim(p_email)) limit 1),
    (select a.target_id from public.audit_log a
      where a.action = 'enrollment.linked_by_phone'
        and lower(a.meta->>'email_da_compra') = lower(btrim(p_email))
      order by a.created_at desc limit 1)
  );
$$;

create or replace function public.presente_ver(p_email text)
returns jsonb
language plpgsql
security definer
set search_path to 'public'
as $$
declare
  v_email text := lower(btrim(coalesce(p_email, '')));
  v_compra record;
  v_claim public.gift_claims;
  v_user uuid;
  v_completo boolean := false;
begin
  if v_email !~ '^[^@\s]+@[^@\s]+\.[^@\s]+$' then
    return jsonb_build_object('status', 'email_invalido');
  end if;

  select * into v_compra from public.presente_compra(v_email);
  if v_compra.transacao is null then
    return jsonb_build_object('status', 'sem_compra');
  end if;

  insert into public.gift_claims (email) values (v_email) on conflict (email) do nothing;
  select * into v_claim from public.gift_claims where email = v_email;

  v_user := public.presente_conta(v_email);
  if v_user is not null then
    select exists (
      select 1 from public.memberships m
      where m.user_id = v_user and m.plan = 'completo' and m.revoked_at is null
        and (m.expires_at is null or m.expires_at > now())
    ) into v_completo;
  end if;

  return jsonb_build_object(
    'status', 'ok',
    'nome', initcap(split_part(btrim(coalesce(v_compra.nome, '')), ' ', 1)),
    'aberto', v_claim.opened_at is not null,
    'completo', v_completo,
    'tem_conta', v_user is not null,
    'oferta', (not v_completo) and now() < v_claim.first_seen_at + interval '1 hour'
  );
end;
$$;

create or replace function public.presente_abrir(p_email text)
returns jsonb
language plpgsql
security definer
set search_path to 'public'
as $$
declare
  v_email text := lower(btrim(coalesce(p_email, '')));
  v_compra record;
  v_curso uuid;
  v_user uuid;
  v_via text;
  v_linhas int;
begin
  select * into v_compra from public.presente_compra(v_email);
  if v_compra.transacao is null then
    return jsonb_build_object('status', 'sem_compra');
  end if;

  select id into v_curso from public.courses where slug = 'curso-embalagens-premium-na-pratica';
  if v_curso is null then
    return jsonb_build_object('status', 'erro', 'motivo', 'curso do presente não encontrado');
  end if;

  v_user := public.presente_conta(v_email);

  if v_user is not null then
    insert into public.enrollments (user_id, course_id, source, granted_at, expires_at)
    values (v_user, v_curso, 'manual', now(), null)
    on conflict (user_id, course_id) do nothing;
    get diagnostics v_linhas = row_count;
    v_via := case when v_linhas > 0 then 'matricula' else 'ja_tinha' end;
  else
    if exists (
      select 1 from public.activation_tokens t
      where t.email = v_email and t.course_id = v_curso and t.used = false
    ) then
      v_via := 'token_existente';
    else
      insert into public.activation_tokens (email, course_id, buyer_name, transaction_id)
      values (v_email, v_curso, v_compra.nome, v_compra.transacao);
      v_via := 'token';
    end if;
  end if;

  insert into public.gift_claims (email, opened_at, granted_via, user_id, transaction_id)
  values (v_email, now(), v_via, v_user, v_compra.transacao)
  on conflict (email) do update
    set opened_at = coalesce(public.gift_claims.opened_at, excluded.opened_at),
        granted_via = coalesce(public.gift_claims.granted_via, excluded.granted_via),
        user_id = coalesce(public.gift_claims.user_id, excluded.user_id),
        transaction_id = coalesce(public.gift_claims.transaction_id, excluded.transaction_id);

  if v_via in ('matricula', 'token') then
    insert into public.audit_log (admin_id, action, target_type, target_id, meta)
    values (null, 'presente.liberado', 'user', v_user,
            jsonb_build_object('email', v_email, 'via', v_via, 'course_id', v_curso,
                               'transaction_id', v_compra.transacao, 'origem', 'presente.handify.com.br'));
  end if;

  return jsonb_build_object('status', 'ok', 'via', v_via, 'tem_conta', v_user is not null);
end;
$$;

create or replace function public.presente_clicou_oferta(p_email text)
returns void
language sql
security definer
set search_path to 'public'
as $$
  update public.gift_claims
     set offer_clicked_at = coalesce(offer_clicked_at, now())
   where email = lower(btrim(p_email));
$$;

-- Só as três funções de entrada ficam abertas para a página.
revoke all on function public.presente_compra(text) from public, anon, authenticated;
revoke all on function public.presente_conta(text) from public, anon, authenticated;
revoke all on function public.presente_ver(text) from public;
revoke all on function public.presente_abrir(text) from public;
revoke all on function public.presente_clicou_oferta(text) from public;
grant execute on function public.presente_ver(text) to anon, authenticated;
grant execute on function public.presente_abrir(text) to anon, authenticated;
grant execute on function public.presente_clicou_oferta(text) to anon, authenticated;

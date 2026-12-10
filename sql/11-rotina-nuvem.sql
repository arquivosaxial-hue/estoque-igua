-- ============================================================
-- ESTOQUE IGUÁ — 11 — ROTINA DO SIENGE NA NUVEM (sem o computador do escritório)
-- ============================================================
-- A Edge Function "rotina-sienge" (supabase/functions/rotina-sienge) faz o
-- mesmo que os scripts do escritório: 1) baixa no Sienge das retiradas
-- pendentes/com erro; 2) leitura do saldo e das movimentações do CC 39.
-- Ela roda dentro do Supabase com a chave secreta (service_role), que só
-- existe lá. As funções de sincronização passam a aceitar a service_role
-- além da chave de sincronização (que continua valendo para o escritório).
--
-- Quem pode disparar a rotina:
--   • o agendamento (pg_cron), com um passe de uso único criado na hora;
--   • o computador do escritório, pedindo um passe com a chave de sincronização;
--   • o administrador logado no app.
--
-- Rodar uma vez no SQL Editor (depois do 10). Pode rodar de novo.
-- O agendamento fica no sql/12 (ligar só depois de testar).
-- ============================================================

create extension if not exists pg_net;
create extension if not exists pg_cron;

-- Chave de sincronização OU chamada da própria Edge Function (service_role).
create or replace function public.ei_chave_sync_ok(p_chave text)
returns boolean language sql stable security definer set search_path = public as $$
  select coalesce(auth.jwt() ->> 'role', '') = 'service_role'
      or coalesce(current_setting('role', true), '') = 'service_role'
      or coalesce((select chave_hash = encode(extensions.digest(coalesce(p_chave, ''), 'sha256'), 'hex')
                   from public.integracao where id = 1), false);
$$;
revoke all on function public.ei_chave_sync_ok(text) from public, anon, authenticated;

-- Mesma função do sql/04; só a conferência da chave passou a usar ei_chave_sync_ok.
create or replace function public.sienge_sincronizar(p_chave text, p_saldos jsonb, p_movimentos jsonb)
returns jsonb language plpgsql security definer set search_path = public as $$
declare
  v_novos int := 0;
  v_n int;
begin
  if not public.ei_chave_sync_ok(p_chave) then
    raise exception 'Chave de sincronização inválida.' using errcode = '28000';
  end if;
  if jsonb_typeof(p_saldos) <> 'array' or jsonb_typeof(p_movimentos) <> 'array' then
    raise exception 'Formato inválido.';
  end if;

  -- 1. Material que apareceu no Sienge e não está no cadastro: cadastra.
  --    Unidade de verba/tonelada/m³/m² = aplicação direta (fora do almoxarifado).
  with novos as (
    select distinct on ((x->>'codigo')::int) (x->>'codigo')::int codigo, x->>'descricao' descricao, coalesce(nullif(x->>'unidade',''),'un') unidade
    from (select jsonb_array_elements(p_saldos) x union all select jsonb_array_elements(p_movimentos)) t
    where (x->>'codigo') ~ '^\d+$'
  ), ins as (
    insert into public.materiais (codigo_sienge, descricao, unidade, categoria, almoxarifado)
    select n.codigo, trim(n.descricao), lower(n.unidade),
           case when lower(n.unidade) in ('vb','t','m3','m2','m³','m²') then 'Aplicação direta' else 'Consumo' end,
           lower(n.unidade) not in ('vb','t','m3','m2','m³','m²')
    from novos n
    where not exists (select 1 from public.materiais m where m.codigo_sienge = n.codigo)
    returning 1
  ) select count(*) into v_novos from ins;

  -- 2. Saldo: quem está na lista recebe o saldo; quem tem código e não está, fica 0.
  update public.materiais m
     set saldo_sienge = coalesce(s.qtd, 0),
         custo_medio  = coalesce(s.custo, m.custo_medio),
         saldo_lido_em = now(), atualizado_em = now()
    from public.materiais m2
    left join (
      select (x->>'codigo')::int codigo, sum((x->>'quantidade')::numeric) qtd, max((x->>'custo_medio')::numeric) custo
      from jsonb_array_elements(p_saldos) x where (x->>'codigo') ~ '^\d+$' group by 1
    ) s on s.codigo = m2.codigo_sienge
   where m.id = m2.id and m2.codigo_sienge is not null;

  -- 3. Movimentações (idempotente pelo id do Sienge).
  insert into public.sienge_movimentos as sm (sienge_id, data, tipo_id, tipo, entrada, documento, numero, serie,
         codigo_sienge, descricao, unidade, quantidade, valor, fornecedor, material_id, lido_em)
  select (x->>'sienge_id')::bigint, (x->>'data')::date, nullif(x->>'tipo_id','')::int, coalesce(x->>'tipo',''),
         coalesce((x->>'entrada')::boolean, true), trim(coalesce(x->>'documento','')), trim(coalesce(x->>'numero','')),
         trim(coalesce(x->>'serie','')), nullif(x->>'codigo','')::int, trim(coalesce(x->>'descricao','')),
         coalesce(x->>'unidade',''), coalesce((x->>'quantidade')::numeric, 0), coalesce((x->>'valor')::numeric, 0),
         trim(coalesce(x->>'fornecedor','')),
         (select id from public.materiais m where m.codigo_sienge = nullif(x->>'codigo','')::int), now()
  from jsonb_array_elements(p_movimentos) x
  where (x->>'sienge_id') ~ '^\d+$'
  on conflict (sienge_id) do update set
    data = excluded.data, tipo_id = excluded.tipo_id, tipo = excluded.tipo, entrada = excluded.entrada,
    documento = excluded.documento, numero = excluded.numero, serie = excluded.serie,
    codigo_sienge = excluded.codigo_sienge, descricao = excluded.descricao, unidade = excluded.unidade,
    quantidade = excluded.quantidade, valor = excluded.valor, fornecedor = excluded.fornecedor,
    material_id = excluded.material_id, lido_em = now();
  get diagnostics v_n = row_count;

  insert into public.sienge_leituras (saldos, movimentos, novos_mat)
  values (jsonb_array_length(p_saldos), jsonb_array_length(p_movimentos), v_novos);

  return jsonb_build_object('saldos', jsonb_array_length(p_saldos), 'movimentos', v_n, 'novos_materiais', v_novos);
end $$;

revoke all on function public.sienge_sincronizar(text, jsonb, jsonb) from public;
grant execute on function public.sienge_sincronizar(text, jsonb, jsonb) to anon, authenticated, service_role;
grant execute on function public.sienge_baixas_pendentes(text, boolean) to service_role;
grant execute on function public.sienge_registrar_baixa(text, uuid, text, text, date, text) to service_role;

-- ------------------------------------------------------------
-- Passes de uso único para disparar a rotina (valem 10 minutos).
-- ------------------------------------------------------------
create table if not exists public.rotina_passes (
  passe      text primary key,
  origem     text not null,
  criado_em  timestamptz not null default now()
);
alter table public.rotina_passes enable row level security;   -- sem regra = ninguém lê pela API
revoke all on public.rotina_passes from anon, authenticated;

-- Cria um passe (usada pelo agendamento, dentro do banco).
create or replace function public.ei_rotina_novo_passe(p_origem text)
returns text language plpgsql volatile security definer set search_path = public as $$
declare v text := encode(extensions.gen_random_bytes(24), 'hex');
begin
  delete from public.rotina_passes where criado_em < now() - interval '1 day';
  insert into public.rotina_passes (passe, origem) values (v, left(coalesce(p_origem, '?'), 40));
  return v;
end $$;
revoke all on function public.ei_rotina_novo_passe(text) from public, anon, authenticated;

-- O computador do escritório pede um passe com a chave de sincronização (teste manual).
create or replace function public.rotina_passe(p_chave text)
returns text language plpgsql volatile security definer set search_path = public as $$
begin
  if not public.ei_chave_sync_ok(p_chave) then
    raise exception 'Chave de sincronização inválida.' using errcode = '28000';
  end if;
  return public.ei_rotina_novo_passe('escritório');
end $$;
revoke all on function public.rotina_passe(text) from public;
grant execute on function public.rotina_passe(text) to anon, authenticated;

-- A Edge Function confere e gasta o passe. Devolve a origem (ou null).
create or replace function public.ei_rotina_usar_passe(p_passe text)
returns text language sql volatile security definer set search_path = public as $$
  delete from public.rotina_passes
   where passe = p_passe and criado_em > now() - interval '10 minutes'
  returning origem;
$$;
revoke all on function public.ei_rotina_usar_passe(text) from public, anon, authenticated;
grant execute on function public.ei_rotina_usar_passe(text) to service_role;

-- ------------------------------------------------------------
-- Histórico das execuções da rotina (o administrador vê no app).
-- ------------------------------------------------------------
create table if not exists public.rotina_execucoes (
  id          bigint generated always as identity primary key,
  quando      timestamptz not null default now(),
  origem      text not null default '',
  simulacao   boolean not null default false,
  ok          boolean not null default true,
  resumo      text not null default '',
  log         text not null default ''
);
create index if not exists idx_rotina_exec_quando on public.rotina_execucoes (quando desc);
alter table public.rotina_execucoes enable row level security;
revoke all on public.rotina_execucoes from anon, authenticated;
grant select on public.rotina_execucoes to authenticated;
grant select, insert, delete on public.rotina_execucoes to service_role;
drop policy if exists rexec_ler on public.rotina_execucoes;
create policy rexec_ler on public.rotina_execucoes for select to authenticated
  using (exists (select 1 from public.perfis p where p.id = auth.uid() and p.papel = 'admin' and p.ativo));

select 'ok' as sql_11;

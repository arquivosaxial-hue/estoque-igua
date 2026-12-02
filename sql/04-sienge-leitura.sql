-- ============================================================
-- ESTOQUE IGUÁ — 04 — LEITURA DO SIENGE (fase 2)
-- ============================================================
-- O script do escritório (scripts/sincronizar_sienge.py) lê no Sienge o
-- saldo do CC 39 e as movimentações (entradas por nota) e manda para a
-- função sienge_sincronizar(). A função só aceita quem mostrar a CHAVE DE
-- SINCRONIZAÇÃO: um código aleatório que fica só no computador do
-- escritório (%USERPROFILE%\.axial\estoque.env). Aqui no banco fica só o
-- hash dela — quem lê o banco não descobre a chave.
--
-- A função só pode: atualizar saldo/custo dos materiais, cadastrar material
-- novo que apareceu no Sienge e gravar movimentações. Não mexe em
-- retiradas, rubricas, colaboradores nem usuários. É por isso que NÃO
-- usamos a service_role/secret key no computador.
--
-- Rodar uma vez no SQL Editor. Pode rodar de novo sem estragar nada.
-- ============================================================

create extension if not exists pgcrypto with schema extensions;

-- Movimentações de estoque do Sienge (CC 39). sienge_id = id do Sienge.
create table if not exists public.sienge_movimentos (
  sienge_id       bigint primary key,
  data            date not null,
  tipo_id         int,
  tipo            text not null default '',
  entrada         boolean not null,              -- true = entrada (INPUT)
  documento       text not null default '',      -- REC, REQ…
  numero          text not null default '',      -- nº da nota / movimento
  serie           text not null default '',
  codigo_sienge   int,
  descricao       text not null default '',
  unidade         text not null default '',
  quantidade      numeric(14,4) not null default 0,
  valor           numeric(14,2) not null default 0,
  fornecedor      text not null default '',
  material_id     uuid references public.materiais(id) on delete set null,
  lido_em         timestamptz not null default now()
);
create index if not exists idx_smov_material on public.sienge_movimentos (material_id, data desc);
create index if not exists idx_smov_data     on public.sienge_movimentos (data desc);

-- Histórico das leituras (o app mostra "Sienge lido em…" e avisa se parou).
create table if not exists public.sienge_leituras (
  id          bigint generated always as identity primary key,
  quando      timestamptz not null default now(),
  saldos      int not null default 0,
  movimentos  int not null default 0,
  novos_mat   int not null default 0,
  obs         text not null default ''
);

-- Guarda o hash da chave de sincronização. Sem regra de acesso = ninguém
-- lê pela API; só as funções SECURITY DEFINER abaixo.
create table if not exists public.integracao (
  id          int primary key default 1 check (id = 1),
  chave_hash  text not null,
  criado_em   timestamptz not null default now()
);

alter table public.sienge_movimentos enable row level security;
alter table public.sienge_leituras   enable row level security;
alter table public.integracao        enable row level security;

drop policy if exists smov_ler on public.sienge_movimentos;
create policy smov_ler on public.sienge_movimentos for select to authenticated using (public.ei_ativo());
drop policy if exists sleit_ler on public.sienge_leituras;
create policy sleit_ler on public.sienge_leituras for select to authenticated using (public.ei_ativo());

revoke all on public.sienge_movimentos, public.sienge_leituras, public.integracao from anon, authenticated;
grant select on public.sienge_movimentos, public.sienge_leituras to authenticated;

-- ------------------------------------------------------------
-- p_saldos:     [{codigo, descricao, unidade, quantidade, custo_medio}]  (estoque atual do CC 39)
-- p_movimentos: [{sienge_id, data, tipo_id, tipo, entrada, documento, numero, serie,
--                 codigo, descricao, unidade, quantidade, valor, fornecedor}]
-- ------------------------------------------------------------
create or replace function public.sienge_sincronizar(p_chave text, p_saldos jsonb, p_movimentos jsonb)
returns jsonb language plpgsql security definer set search_path = public as $$
declare
  v_ok boolean;
  v_novos int := 0;
  v_n int;
begin
  select chave_hash = encode(extensions.digest(coalesce(p_chave, ''), 'sha256'), 'hex')
    into v_ok from public.integracao where id = 1;
  if not coalesce(v_ok, false) then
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
grant execute on function public.sienge_sincronizar(text, jsonb, jsonb) to anon, authenticated;

-- ------------------------------------------------------------
-- Definir/trocar a chave (rodar à parte, colando o HASH que o script
-- gera com:  python scripts/sincronizar_sienge.py --nova-chave ).
--   insert into public.integracao (id, chave_hash) values (1, 'HASH_AQUI')
--   on conflict (id) do update set chave_hash = excluded.chave_hash, criado_em = now();
-- ------------------------------------------------------------

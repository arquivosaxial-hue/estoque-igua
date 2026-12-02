-- ============================================================
-- ESTOQUE IGUÁ — 05 — INVENTÁRIO (contagem física pelo app)
-- ============================================================
-- O admin abre um inventário: o app tira uma "foto" da lista de materiais
-- (com o saldo do Sienge daquele momento). O almoxarife conta no celular,
-- item por item. O SALDO DO SIENGE NÃO APARECE PARA QUEM CONTA (contagem
-- às cegas): a coluna nem é liberada para leitura; só o admin vê, pela
-- função inventario_conferencia().
--
-- Rodar uma vez no SQL Editor (depois do 01 e do 04). Pode rodar de novo.
-- ============================================================

-- Material que já teve saída (tipo 99) ou entrada no estoque: entra no
-- inventário "com movimento". Os códigos abaixo vieram do Sienge em 02/12/2026;
-- os novos são marcados pelas entradas/saldo/retiradas automaticamente.
alter table public.materiais add column if not exists teve_movimento boolean not null default false;
update public.materiais set teve_movimento = true where codigo_sienge in (
561,804,806,1001,1167,1182,1367,1529,4678,4702,4703,4705,4707,4715,4756,4787,4788,4811,4812,4813,4814,4815,4816,4817,4852,4869,4870,4871,4872,4873,4874,4875,4876,4893,4894,4895,4896,5250,5256,5257,5258,5259,5261,5276,5288,5289,5314,5316,5319,5334,5338,5390,5391,5419,5455,5461,5462,5463,5494,5495,5496,5497,5523,5535,5536,5544,5557,5580,5581,5611,5612,5613,5625,5631,5638,5653,5667,5710,5753,5757,5762,5829,5830,5840,5867,5878,6147,6158,6169,6189,6223,6249,6250,6262,6276,6279,6280,6288,6300,6316,6317,6339,6441,6480,6499,6508,6632,6643,6645,6649,6650,6656,6657,6716,6723,6772,6829,6885,6889,6928,6963,6974,7005,7049,7154,7161,7187,7190,7208,7214,7215,7238,7257,7259,7263,7294,7296,7297,7333,7399,7467,7568,7615,7618,7644,7670,7877,7888,10485,10554,10703,11057,11078,11150,11252,11253,11254,11284);

create table if not exists public.inventarios (
  id               uuid primary key default gen_random_uuid(),
  numero           bigint generated always as identity unique,
  titulo           text not null,
  escopo           text not null default 'movimento' check (escopo in ('movimento','todos')),
  status           text not null default 'aberto' check (status in ('aberto','fechado')),
  criado_em        timestamptz not null default now(),
  criado_por_nome  text not null default '',
  fechado_em       timestamptz,
  fechado_por_nome text
);

create table if not exists public.inventario_itens (
  id               uuid primary key default gen_random_uuid(),
  inventario_id    uuid not null references public.inventarios(id) on delete cascade,
  material_id      uuid references public.materiais(id) on delete set null,
  codigo_sienge    int,
  descricao        text not null,
  unidade          text not null default '',
  categoria        text not null default '',
  extra            boolean not null default false,   -- achado no almoxarifado, fora da lista
  saldo_sienge     numeric(14,4),                    -- foto na abertura (só o admin vê)
  custo_medio      numeric(14,4),                    -- idem
  quantidade       numeric(14,4) check (quantidade is null or quantidade >= 0),
  local            text not null default '',
  obs              text not null default '',
  contado_por_nome text,
  contado_em       timestamptz,
  ordem            int not null default 0
);
create index if not exists idx_invit_inv on public.inventario_itens (inventario_id, ordem);

alter table public.inventarios      enable row level security;
alter table public.inventario_itens enable row level security;
drop policy if exists inv_ler on public.inventarios;
create policy inv_ler on public.inventarios for select to authenticated using (public.ei_ativo());
drop policy if exists invit_ler on public.inventario_itens;
create policy invit_ler on public.inventario_itens for select to authenticated using (public.ei_ativo());

-- Só leitura pela API, e sem as colunas de saldo/custo. Gravação só pelas funções.
revoke all on public.inventarios, public.inventario_itens from anon, authenticated;
grant select on public.inventarios to authenticated;
grant select (id, inventario_id, material_id, codigo_sienge, descricao, unidade, categoria, extra,
              quantidade, local, obs, contado_por_nome, contado_em, ordem)
  on public.inventario_itens to authenticated;

create or replace function public.ei_meu_nome()
returns text language sql stable security definer set search_path = public as $$
  select coalesce((select nome from public.perfis where id = auth.uid()), '');
$$;

-- Abrir (admin). Só um inventário aberto por vez.
create or replace function public.inventario_abrir(p_titulo text, p_escopo text default 'movimento')
returns uuid language plpgsql security definer set search_path = public as $$
declare v_id uuid;
begin
  if not public.ei_eh_admin() then raise exception 'Só o administrador abre inventário.'; end if;
  if exists (select 1 from public.inventarios where status = 'aberto') then
    raise exception 'Já existe um inventário aberto. Feche-o antes de abrir outro.';
  end if;
  if coalesce(trim(p_titulo), '') = '' then raise exception 'Informe o título.'; end if;
  insert into public.inventarios (titulo, escopo, criado_por_nome)
  values (trim(p_titulo), case when p_escopo = 'todos' then 'todos' else 'movimento' end, public.ei_meu_nome())
  returning id into v_id;

  insert into public.inventario_itens (inventario_id, material_id, codigo_sienge, descricao, unidade, categoria, saldo_sienge, custo_medio, ordem)
  select v_id, m.id, m.codigo_sienge, m.descricao, m.unidade, m.categoria, m.saldo_sienge, m.custo_medio,
         row_number() over (order by array_position(array['EPI','Ferramenta','Consumo'], m.categoria), upper(m.descricao))
  from public.materiais m
  where m.ativo and m.almoxarifado
    and (p_escopo = 'todos' or m.teve_movimento or coalesce(m.saldo_sienge, 0) > 0
         or exists (select 1 from public.sienge_movimentos s where s.material_id = m.id)
         or exists (select 1 from public.retirada_itens r where r.material_id = m.id));
  return v_id;
end $$;

-- Contar um item (quem conta: almoxarife ou admin). Quantidade vazia = desfaz.
create or replace function public.inventario_contar(p_item uuid, p_qtd numeric, p_local text default '', p_obs text default '')
returns jsonb language plpgsql security definer set search_path = public as $$
declare v_st text; v_nome text := public.ei_meu_nome(); v_quando timestamptz := now();
begin
  if not public.ei_ativo() then raise exception 'Acesso não autorizado.'; end if;
  select i.status into v_st from public.inventario_itens t join public.inventarios i on i.id = t.inventario_id where t.id = p_item;
  if v_st is null then raise exception 'Item não encontrado.'; end if;
  if v_st <> 'aberto' then raise exception 'Este inventário já foi fechado.'; end if;
  if p_qtd is not null and p_qtd < 0 then raise exception 'Quantidade não pode ser negativa.'; end if;
  update public.inventario_itens
     set quantidade = p_qtd, local = left(coalesce(trim(p_local), ''), 120), obs = left(coalesce(trim(p_obs), ''), 300),
         contado_por_nome = case when p_qtd is null then null else v_nome end,
         contado_em = case when p_qtd is null then null else v_quando end
   where id = p_item;
  return jsonb_build_object('contado_por_nome', case when p_qtd is null then null else v_nome end,
                            'contado_em', case when p_qtd is null then null else v_quando end);
end $$;

-- Item achado no almoxarifado que não estava na lista.
create or replace function public.inventario_extra(p_inv uuid, p_desc text, p_un text, p_qtd numeric, p_local text default '', p_obs text default '')
returns uuid language plpgsql security definer set search_path = public as $$
declare v_id uuid;
begin
  if not public.ei_ativo() then raise exception 'Acesso não autorizado.'; end if;
  if not exists (select 1 from public.inventarios where id = p_inv and status = 'aberto') then raise exception 'Este inventário já foi fechado.'; end if;
  if coalesce(trim(p_desc), '') = '' then raise exception 'Escreva o nome do material.'; end if;
  if p_qtd is null or p_qtd < 0 then raise exception 'Informe a quantidade.'; end if;
  insert into public.inventario_itens (inventario_id, descricao, unidade, categoria, extra, quantidade, local, obs, contado_por_nome, contado_em, ordem)
  values (p_inv, upper(left(trim(p_desc), 200)), lower(coalesce(nullif(trim(p_un), ''), 'un')), 'Fora da lista', true, p_qtd,
          left(coalesce(trim(p_local), ''), 120), left(coalesce(trim(p_obs), ''), 300), public.ei_meu_nome(), now(), 100000)
  returning id into v_id;
  return v_id;
end $$;

-- Apagar item extra lançado por engano (só enquanto aberto).
create or replace function public.inventario_apagar_extra(p_item uuid)
returns void language plpgsql security definer set search_path = public as $$
begin
  if not public.ei_ativo() then raise exception 'Acesso não autorizado.'; end if;
  delete from public.inventario_itens t using public.inventarios i
   where t.id = p_item and t.extra and i.id = t.inventario_id and i.status = 'aberto';
end $$;

-- Fechar / reabrir (admin).
create or replace function public.inventario_status(p_inv uuid, p_status text)
returns void language plpgsql security definer set search_path = public as $$
begin
  if not public.ei_eh_admin() then raise exception 'Só o administrador fecha ou reabre o inventário.'; end if;
  if p_status not in ('aberto','fechado') then raise exception 'Situação inválida.'; end if;
  if p_status = 'aberto' and exists (select 1 from public.inventarios where status = 'aberto' and id <> p_inv) then
    raise exception 'Já existe outro inventário aberto.';
  end if;
  update public.inventarios
     set status = p_status,
         fechado_em = case when p_status = 'fechado' then now() end,
         fechado_por_nome = case when p_status = 'fechado' then public.ei_meu_nome() end
   where id = p_inv;
end $$;

-- Conferência (admin): contagem × saldo do Sienge na abertura.
create or replace function public.inventario_conferencia(p_inv uuid)
returns table (id uuid, codigo_sienge int, descricao text, unidade text, categoria text, extra boolean,
               saldo_sienge numeric, custo_medio numeric, quantidade numeric, local text, obs text,
               contado_por_nome text, contado_em timestamptz, ordem int)
language plpgsql stable security definer set search_path = public as $$
begin
  if not public.ei_eh_admin() then raise exception 'Só o administrador vê a conferência.'; end if;
  return query select t.id, t.codigo_sienge, t.descricao, t.unidade, t.categoria, t.extra, t.saldo_sienge, t.custo_medio,
                      t.quantidade, t.local, t.obs, t.contado_por_nome, t.contado_em, t.ordem
                 from public.inventario_itens t where t.inventario_id = p_inv order by t.ordem, t.descricao;
end $$;

revoke all on function public.inventario_abrir(text, text), public.inventario_contar(uuid, numeric, text, text),
  public.inventario_extra(uuid, text, text, numeric, text, text), public.inventario_apagar_extra(uuid),
  public.inventario_status(uuid, text), public.inventario_conferencia(uuid), public.ei_meu_nome() from public, anon;
grant execute on function public.inventario_abrir(text, text), public.inventario_contar(uuid, numeric, text, text),
  public.inventario_extra(uuid, text, text, numeric, text, text), public.inventario_apagar_extra(uuid),
  public.inventario_status(uuid, text), public.inventario_conferencia(uuid), public.ei_meu_nome() to authenticated;

select count(*) filter (where teve_movimento) com_movimento,
       count(*) filter (where ativo and almoxarifado and (teve_movimento or coalesce(saldo_sienge,0) > 0)) entram_no_inventario
from public.materiais;

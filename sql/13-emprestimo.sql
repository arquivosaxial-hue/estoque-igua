-- ============================================================
-- ESTOQUE IGUÁ — 13 — EMPRÉSTIMO DE MATERIAL
-- ============================================================
-- Empréstimo = o material sai e VOLTA (ferramenta, equipamento). Decisões
-- do administrador (14/12/2026):
--   • qualquer usuário que registra retirada pode registrar empréstimo;
--   • sem prazo de devolução;
--   • a devolução é registrada só pelo almoxarifado/admin (sem rubrica);
--   • empréstimo NÃO entra no PDF do Reg. 7.5.5 (tem relatório próprio).
-- Empréstimo não vai para a baixa do Sienge (sienge_status = 'emprestimo').
-- Se o material não volta (perdeu, quebrou, consumiu): "virar retirada" →
-- a parte não devolvida vira consumo e entra na baixa automática, com a
-- data do dia em que virou retirada.
-- Rodar uma vez no SQL Editor (depois do 12). Pode rodar de novo.
-- ============================================================

alter table public.retiradas add column if not exists emprestimo       boolean not null default false;
alter table public.retiradas add column if not exists devolvida_em     timestamptz;   -- tudo devolvido
alter table public.retiradas add column if not exists convertida_em    timestamptz;   -- virou retirada (não volta)
alter table public.retiradas add column if not exists convertida_por   text;
alter table public.retiradas add column if not exists convertida_motivo text;
alter table public.retirada_itens add column if not exists devolvido numeric(14,4) not null default 0;

alter table public.retiradas drop constraint if exists retiradas_sienge_status_check;
alter table public.retiradas add constraint retiradas_sienge_status_check
  check (sienge_status in ('pendente','lancada','erro','nao_lancar','emprestimo'));
alter table public.retirada_itens drop constraint if exists retirada_itens_devolvido_check;
alter table public.retirada_itens add constraint retirada_itens_devolvido_check
  check (devolvido >= 0 and devolvido <= quantidade);

create index if not exists idx_retiradas_emprestimo on public.retiradas (criado_em desc)
  where emprestimo and cancelada_em is null and devolvida_em is null and convertida_em is null;

-- Cada devolução (pode ser parcial: pegou 2, devolveu 1).
create table if not exists public.emprestimo_devolucoes (
  id                 bigint generated always as identity primary key,
  retirada_id        uuid not null references public.retiradas(id) on delete cascade,
  item_id            uuid not null references public.retirada_itens(id) on delete cascade,
  quantidade         numeric(14,4) not null check (quantidade > 0),
  recebido_por_id    uuid references public.perfis(id) on delete set null,
  recebido_por_nome  text not null default '',
  obs                text not null default '',
  criado_em          timestamptz not null default now()
);
create index if not exists idx_emp_dev_ret on public.emprestimo_devolucoes (retirada_id);
alter table public.emprestimo_devolucoes enable row level security;
revoke all on public.emprestimo_devolucoes from anon, authenticated;
grant select on public.emprestimo_devolucoes to authenticated;
drop policy if exists empdev_ler on public.emprestimo_devolucoes;
-- quem enxerga a retirada (regra da tabela retiradas) enxerga as devoluções dela
create policy empdev_ler on public.emprestimo_devolucoes for select to authenticated
  using (public.ei_ativo() and exists (select 1 from public.retiradas r where r.id = retirada_id));

-- Registrar retirada OU empréstimo (p.emprestimo = true). Igual ao sql/08 + empréstimo.
create or replace function public.registrar_retirada(p jsonb)
returns jsonb language plpgsql security definer set search_path = public as $$
declare
  v_id     uuid := nullif(p->>'id','')::uuid;
  v_col    public.colaboradores%rowtype;
  v_eu     public.perfis%rowtype;
  v_itens  jsonb := coalesce(p->'itens', '[]'::jsonb);
  v_rub    text  := coalesce(p->>'rubrica_path', '');
  v_foto   text  := nullif(p->>'foto_path', '');
  v_motivo text  := nullif(p->>'foto_motivo', '');
  v_avulso boolean := false;
  v_nome   text;
  v_func   text;
  v_num    bigint;
  v_i      jsonb;
  v_mat    public.materiais%rowtype;
  v_q      numeric;
  v_ordem  int := 0;
  v_emp    boolean := coalesce((p->>'emprestimo')::boolean, false);
begin
  if auth.uid() is null or not public.ei_ativo() then
    raise exception 'Acesso não autorizado.';
  end if;
  if v_id is null then raise exception 'Retirada sem identificador.'; end if;

  select numero into v_num from public.retiradas where id = v_id;
  if found then return jsonb_build_object('numero', v_num, 'repetida', true); end if;

  if nullif(p->>'colaborador_id','') is not null then
    select * into v_col from public.colaboradores where id = (p->>'colaborador_id')::uuid;
    if not found then raise exception 'Colaborador não encontrado no efetivo.'; end if;
    v_nome := v_col.nome; v_func := v_col.funcao;
  else
    v_avulso := true;
    v_nome := upper(regexp_replace(trim(coalesce(p->'colaborador_avulso'->>'nome', '')), '\s+', ' ', 'g'));
    v_func := left(trim(coalesce(p->'colaborador_avulso'->>'funcao', '')), 80);
    if length(v_nome) < 5 or position(' ' in v_nome) = 0 then
      raise exception 'Escreva o nome completo de quem está retirando.';
    end if;
    v_nome := left(v_nome, 120);
  end if;

  if v_rub = '' or v_rub not like 'retiradas/%' then raise exception 'Falta a rubrica do colaborador.'; end if;
  if v_foto is null then raise exception 'A retirada só fecha com a foto.'; end if;
  if v_foto not like 'retiradas/%' then raise exception 'Foto inválida.'; end if;
  v_motivo := null;
  if jsonb_typeof(v_itens) <> 'array' or jsonb_array_length(v_itens) = 0 then
    raise exception 'Inclua pelo menos um material.';
  end if;
  if jsonb_array_length(v_itens) > 40 then raise exception 'Máximo de 40 materiais por retirada.'; end if;

  select * into v_eu from public.perfis where id = auth.uid();

  insert into public.retiradas (id, colaborador_id, colaborador_nome, colaborador_matricula, colaborador_funcao, colaborador_avulso,
                                almoxarife_id, almoxarife_nome, rubrica_path, rubrica_almox_path, foto_path, foto_motivo, observacao,
                                emprestimo, sienge_status)
  values (v_id, v_col.id, v_nome, coalesce(v_col.matricula,''), coalesce(v_func,''), v_avulso,
          v_eu.id, v_eu.nome, v_rub, v_eu.rubrica_path, v_foto, v_motivo, left(coalesce(p->>'observacao',''), 500),
          v_emp, case when v_emp then 'emprestimo' else 'pendente' end)
  returning numero into v_num;

  for v_i in select * from jsonb_array_elements(v_itens) loop
    select * into v_mat from public.materiais where id = nullif(v_i->>'material_id','')::uuid;
    if not found then raise exception 'Material não encontrado.'; end if;
    v_q := nullif(v_i->>'quantidade','')::numeric;
    if v_q is null or v_q <= 0 then raise exception 'Quantidade inválida em %.', v_mat.descricao; end if;
    v_ordem := v_ordem + 1;
    insert into public.retirada_itens (retirada_id, material_id, codigo_sienge, descricao, unidade, quantidade, ordem)
    values (v_id, v_mat.id, v_mat.codigo_sienge, v_mat.descricao, v_mat.unidade, v_q, v_ordem);
  end loop;

  return jsonb_build_object('numero', v_num, 'emprestimo', v_emp);
end $$;
revoke all on function public.registrar_retirada(jsonb) from public, anon;
grant execute on function public.registrar_retirada(jsonb) to authenticated;

-- Devolução: p_itens = [{item_id, quantidade}]. Só almoxarifado/admin.
create or replace function public.devolver_emprestimo(p_id uuid, p_itens jsonb, p_obs text default '')
returns jsonb language plpgsql security definer set search_path = public as $$
declare
  v_r   public.retiradas%rowtype;
  v_eu  public.perfis%rowtype;
  v_i   jsonb;
  v_it  public.retirada_itens%rowtype;
  v_q   numeric;
  v_n   int := 0;
begin
  if auth.uid() is null or not public.ei_ativo() or public.ei_eh_liberador() then
    raise exception 'Só o almoxarifado registra devolução.';
  end if;
  select * into v_r from public.retiradas where id = p_id for update;
  if not found or not v_r.emprestimo then raise exception 'Empréstimo não encontrado.'; end if;
  if v_r.cancelada_em is not null then raise exception 'Este empréstimo foi cancelado.'; end if;
  if v_r.convertida_em is not null then raise exception 'Este empréstimo já virou retirada.'; end if;
  if v_r.devolvida_em is not null then raise exception 'Este empréstimo já foi devolvido.'; end if;
  if jsonb_typeof(p_itens) <> 'array' then raise exception 'Formato inválido.'; end if;
  select * into v_eu from public.perfis where id = auth.uid();
  for v_i in select * from jsonb_array_elements(p_itens) loop
    v_q := nullif(v_i->>'quantidade','')::numeric;
    if v_q is null or v_q = 0 then continue; end if;
    select * into v_it from public.retirada_itens where id = (v_i->>'item_id')::uuid and retirada_id = p_id for update;
    if not found then raise exception 'Item não encontrado.'; end if;
    if v_q < 0 or v_q > v_it.quantidade - v_it.devolvido + 1e-9 then
      raise exception 'Quantidade devolvida maior que a emprestada em %.', v_it.descricao;
    end if;
    update public.retirada_itens set devolvido = devolvido + v_q where id = v_it.id;
    insert into public.emprestimo_devolucoes (retirada_id, item_id, quantidade, recebido_por_id, recebido_por_nome, obs)
    values (p_id, v_it.id, v_q, v_eu.id, v_eu.nome, left(coalesce(p_obs,''), 300));
    v_n := v_n + 1;
  end loop;
  if v_n = 0 then raise exception 'Informe a quantidade devolvida.'; end if;
  if not exists (select 1 from public.retirada_itens where retirada_id = p_id and quantidade - devolvido > 1e-9) then
    update public.retiradas set devolvida_em = now() where id = p_id;
    return jsonb_build_object('completo', true);
  end if;
  return jsonb_build_object('completo', false);
end $$;
revoke all on function public.devolver_emprestimo(uuid, jsonb, text) from public, anon;
grant execute on function public.devolver_emprestimo(uuid, jsonb, text) to authenticated;

-- Não vai voltar: o que não foi devolvido vira consumo e entra na baixa do Sienge.
create or replace function public.converter_emprestimo(p_id uuid, p_motivo text)
returns void language plpgsql security definer set search_path = public as $$
declare v_r public.retiradas%rowtype; v_nome text;
begin
  if auth.uid() is null or not public.ei_ativo() or public.ei_eh_liberador() then
    raise exception 'Só o almoxarifado faz isso.';
  end if;
  if coalesce(trim(p_motivo),'') = '' then raise exception 'Informe o motivo (perdeu, quebrou, consumiu…).'; end if;
  select * into v_r from public.retiradas where id = p_id for update;
  if not found or not v_r.emprestimo then raise exception 'Empréstimo não encontrado.'; end if;
  if v_r.cancelada_em is not null or v_r.convertida_em is not null or v_r.devolvida_em is not null then
    raise exception 'Este empréstimo não está mais em aberto.';
  end if;
  select nome into v_nome from public.perfis where id = auth.uid();
  update public.retiradas set convertida_em = now(), convertida_por = v_nome,
         convertida_motivo = left(p_motivo, 300), sienge_status = 'pendente'
   where id = p_id;
end $$;
revoke all on function public.converter_emprestimo(uuid, text) from public, anon;
grant execute on function public.converter_emprestimo(uuid, text) to authenticated;

-- Baixa no Sienge: igual ao sql/10, mas manda só o que NÃO foi devolvido e,
-- para empréstimo que virou retirada, usa a data em que virou.
create or replace function public.sienge_baixas_pendentes(p_chave text, p_simular boolean default false)
returns jsonb language plpgsql security definer set search_path = public as $$
declare v_desde date;
begin
  if not public.ei_chave_sync_ok(p_chave) then
    raise exception 'Chave de sincronização inválida.' using errcode = '28000';
  end if;
  select baixa_desde into v_desde from public.integracao where id = 1;
  return jsonb_build_object('baixa_desde', v_desde, 'retiradas', coalesce((
    select jsonb_agg(jsonb_build_object(
             'id', r.id, 'numero', r.numero, 'status', r.sienge_status, 'erro', r.sienge_erro,
             'data', (coalesce(r.convertida_em, r.criado_em) at time zone 'America/Sao_Paulo')::date,
             'colaborador', r.colaborador_nome, 'liberado_por', r.almoxarife_nome,
             'itens', (select jsonb_agg(jsonb_build_object('codigo', i.codigo_sienge, 'descricao', i.descricao,
                                                           'unidade', i.unidade, 'quantidade', i.quantidade - i.devolvido) order by i.ordem)
                       from public.retirada_itens i where i.retirada_id = r.id and i.quantidade - i.devolvido > 0))
           order by coalesce(r.convertida_em, r.criado_em))
    from public.retiradas r
    where (v_desde is not null or p_simular)
      and r.cancelada_em is null
      and r.sienge_status in ('pendente', 'erro')
      and (v_desde is null or (coalesce(r.convertida_em, r.criado_em) at time zone 'America/Sao_Paulo')::date >= v_desde)), '[]'::jsonb));
end $$;
revoke all on function public.sienge_baixas_pendentes(text, boolean) from public;
grant execute on function public.sienge_baixas_pendentes(text, boolean) to anon, authenticated, service_role;

select 'ok' as sql_13;

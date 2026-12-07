-- ============================================================
-- ESTOQUE IGUÁ — 07 — RETIRADA PARA PESSOA NÃO CADASTRADA
-- ============================================================
-- Quem não está no efetivo (PJ, visitante, terceirizado) pode retirar:
-- o almoxarife digita o nome. A retirada guarda o nome digitado, sem
-- vínculo com o efetivo, e fica marcada como "não cadastrado".
-- Rubrica e foto continuam obrigatórias como em qualquer retirada.
--
-- Rodar uma vez no SQL Editor (depois do 06). Pode rodar de novo.
-- ============================================================

alter table public.retiradas add column if not exists colaborador_avulso boolean not null default false;

-- A marca também não muda depois de gravada (igual nome, rubrica, foto…).
create or replace function public.ei_carimbar()
returns trigger language plpgsql as $$
begin
  new.atualizado_em := now();
  if tg_op = 'UPDATE' and tg_table_name = 'retiradas' then
    new.criado_em := old.criado_em;
    new.colaborador_id := old.colaborador_id;
    new.colaborador_nome := old.colaborador_nome;
    new.colaborador_matricula := old.colaborador_matricula;
    new.colaborador_avulso := old.colaborador_avulso;
    new.almoxarife_id := old.almoxarife_id;
    new.almoxarife_nome := old.almoxarife_nome;
    new.rubrica_path := old.rubrica_path;
    new.rubrica_almox_path := old.rubrica_almox_path;
    new.foto_path := old.foto_path;
    new.foto_motivo := old.foto_motivo;
  end if;
  return new;
end $$;

-- p = { id, colaborador_id | colaborador_avulso: {nome, funcao}, rubrica_path, foto_path?, foto_motivo?, observacao, itens }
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
  if v_foto is not null and v_foto not like 'retiradas/%' then raise exception 'Foto inválida.'; end if;
  if v_foto is not null then v_motivo := null; end if;
  if v_motivo is not null and v_motivo not in ('recusou', 'indisponivel') then v_motivo := null; end if;
  if jsonb_typeof(v_itens) <> 'array' or jsonb_array_length(v_itens) = 0 then
    raise exception 'Inclua pelo menos um material.';
  end if;
  if jsonb_array_length(v_itens) > 40 then raise exception 'Máximo de 40 materiais por retirada.'; end if;

  select * into v_eu from public.perfis where id = auth.uid();

  insert into public.retiradas (id, colaborador_id, colaborador_nome, colaborador_matricula, colaborador_funcao, colaborador_avulso,
                                almoxarife_id, almoxarife_nome, rubrica_path, rubrica_almox_path, foto_path, foto_motivo, observacao)
  values (v_id, v_col.id, v_nome, coalesce(v_col.matricula,''), coalesce(v_func,''), v_avulso,
          v_eu.id, v_eu.nome, v_rub, v_eu.rubrica_path, v_foto, v_motivo, left(coalesce(p->>'observacao',''), 500))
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

  return jsonb_build_object('numero', v_num);
end $$;
revoke all on function public.registrar_retirada(jsonb) from public, anon;
grant execute on function public.registrar_retirada(jsonb) to authenticated;

-- Encarregado PJ (não vem na planilha do RH).
insert into public.colaboradores (matricula, nome, funcao, situacao)
values ('0000PJ', 'MICHEL ALESSANDRO DA SILVA', 'ENCARREGADO', 'ativo')
on conflict (matricula) do update set nome = excluded.nome, funcao = excluded.funcao, situacao = 'ativo', atualizado_em = now();

select (select count(*) from information_schema.columns where table_name = 'retiradas' and column_name = 'colaborador_avulso') coluna_avulso,
       (select nome || ' · ' || funcao || ' · ' || situacao from public.colaboradores where matricula = '0000PJ') michel;

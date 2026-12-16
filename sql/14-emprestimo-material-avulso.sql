-- ============================================================
-- ESTOQUE IGUÁ — 14 — EMPRÉSTIMO DE MATERIAL NÃO CADASTRADO
-- ============================================================
-- Pedido do administrador (16/12/2026): no EMPRÉSTIMO o liberador pode
-- digitar um material que não está no estoque (ex.: chave Philips sem
-- cadastro). Esse item:
--   • fica com material_avulso = true, sem material_id e sem código Sienge;
--   • não mexe no saldo e nunca vai para a baixa do Sienge;
--   • tem devolução normal. Se "virar retirada", só os itens do estoque
--     entram na baixa (se não sobrar nenhum, fica 'nao_lancar').
-- Retirada (consumo) continua só com material cadastrado. Se precisar
-- cadastrar no Sienge, o liberador pede ao administrador.
-- Rodar uma vez no SQL Editor (depois do 13). Pode rodar de novo.
-- ============================================================

alter table public.retirada_itens add column if not exists material_avulso boolean not null default false;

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
  v_desc   text;
  v_un     text;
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
    v_q := nullif(v_i->>'quantidade','')::numeric;
    if nullif(v_i->>'material_id','') is null and v_i ? 'avulso' then
      -- material que não está no estoque, digitado pelo liberador: só em empréstimo
      if not v_emp then raise exception 'Material não cadastrado só pode entrar em empréstimo.'; end if;
      v_desc := upper(regexp_replace(trim(coalesce(v_i->'avulso'->>'descricao', '')), '\s+', ' ', 'g'));
      v_un   := lower(left(trim(coalesce(nullif(v_i->'avulso'->>'unidade', ''), 'un')), 10));
      if length(v_desc) < 3 then raise exception 'Escreva o nome do material não cadastrado.'; end if;
      v_desc := left(v_desc, 120);
      if v_q is null or v_q <= 0 then raise exception 'Quantidade inválida em %.', v_desc; end if;
      v_ordem := v_ordem + 1;
      insert into public.retirada_itens (retirada_id, material_id, codigo_sienge, descricao, unidade, quantidade, ordem, material_avulso)
      values (v_id, null, null, v_desc, v_un, v_q, v_ordem, true);
      continue;
    end if;
    select * into v_mat from public.materiais where id = nullif(v_i->>'material_id','')::uuid;
    if not found then raise exception 'Material não encontrado.'; end if;
    if v_q is null or v_q <= 0 then raise exception 'Quantidade inválida em %.', v_mat.descricao; end if;
    v_ordem := v_ordem + 1;
    insert into public.retirada_itens (retirada_id, material_id, codigo_sienge, descricao, unidade, quantidade, ordem)
    values (v_id, v_mat.id, v_mat.codigo_sienge, v_mat.descricao, v_mat.unidade, v_q, v_ordem);
  end loop;

  return jsonb_build_object('numero', v_num, 'emprestimo', v_emp);
end $$;
revoke all on function public.registrar_retirada(jsonb) from public, anon;
grant execute on function public.registrar_retirada(jsonb) to authenticated;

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
         convertida_motivo = left(p_motivo, 300),
         -- só material do estoque vai para a baixa; se o que ficou é tudo não cadastrado, não há o que baixar
         sienge_status = case when exists (select 1 from public.retirada_itens i where i.retirada_id = p_id
                                             and not i.material_avulso and i.quantidade - i.devolvido > 1e-9)
                              then 'pendente' else 'nao_lancar' end
   where id = p_id;
end $$;
revoke all on function public.converter_emprestimo(uuid, text) from public, anon;
grant execute on function public.converter_emprestimo(uuid, text) to authenticated;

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
                       from public.retirada_itens i where i.retirada_id = r.id and not i.material_avulso and i.quantidade - i.devolvido > 0))
           order by coalesce(r.convertida_em, r.criado_em))
    from public.retiradas r
    where (v_desde is not null or p_simular)
      and r.cancelada_em is null
      and r.sienge_status in ('pendente', 'erro')
      and (v_desde is null or (coalesce(r.convertida_em, r.criado_em) at time zone 'America/Sao_Paulo')::date >= v_desde)), '[]'::jsonb));
end $$;
revoke all on function public.sienge_baixas_pendentes(text, boolean) from public;
grant execute on function public.sienge_baixas_pendentes(text, boolean) to anon, authenticated, service_role;

select 'ok' as sql_14;

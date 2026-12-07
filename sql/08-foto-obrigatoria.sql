-- ============================================================
-- ESTOQUE IGUÁ — 08 — FOTO OBRIGATÓRIA NA RETIRADA
-- ============================================================
-- Decisão de 07/12/2026: a retirada só fecha com a foto do colaborador.
-- O app não oferece mais "sem foto"; o servidor também recusa.
-- As retiradas antigas sem foto continuam como estão.
--
-- Rodar uma vez no SQL Editor (depois do 07). Pode rodar de novo.
-- ============================================================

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
  if v_foto is null then raise exception 'A retirada só fecha com a foto.'; end if;
  if v_foto not like 'retiradas/%' then raise exception 'Foto inválida.'; end if;
  v_motivo := null;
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

select position('só fecha com a foto' in prosrc) > 0 as foto_obrigatoria from pg_proc where proname = 'registrar_retirada';

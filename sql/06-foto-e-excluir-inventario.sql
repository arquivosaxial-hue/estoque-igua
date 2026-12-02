-- ============================================================
-- ESTOQUE IGUÁ — 06 — FOTO NA RETIRADA + EXCLUIR INVENTÁRIO
-- ============================================================
-- 1) Foto do rosto logo depois da rubrica (mesma ideia do app da DTS):
--    impede que um colaborador rubrique pelo outro. A foto NÃO trava a
--    retirada: se a pessoa não autorizar ou a câmera não abrir, o app pede
--    o motivo e registra (ausência de foto sem explicação não serve de nada,
--    e consentimento que não pode ser recusado não é consentimento — LGPD).
--      retiradas/<id>-foto.jpg  no mesmo bucket privado das rubricas.
-- 2) Excluir inventário (só admin), aberto ou fechado.
--
-- Rodar uma vez no SQL Editor (depois do 01 e do 05). Pode rodar de novo.
-- ============================================================

alter table public.retiradas add column if not exists foto_path   text;
alter table public.retiradas add column if not exists foto_motivo text;
alter table public.retiradas drop constraint if exists retiradas_foto_motivo_ck;
alter table public.retiradas add constraint retiradas_foto_motivo_ck
  check (foto_motivo is null or foto_motivo in ('recusou', 'indisponivel'));

-- Bucket: passa a aceitar JPEG (foto) além de PNG (rubrica). 1 MB folga bem
-- para a foto de 640 px que o app grava.
update storage.buckets
   set allowed_mime_types = array['image/png', 'image/jpeg'], file_size_limit = 1048576
 where id = 'rubricas';

-- Na retirada, o que foi assinado (e fotografado) NUNCA muda.
create or replace function public.ei_carimbar()
returns trigger language plpgsql as $$
begin
  new.atualizado_em := now();
  if tg_op = 'UPDATE' and tg_table_name = 'retiradas' then
    new.criado_em := old.criado_em;
    new.colaborador_id := old.colaborador_id;
    new.colaborador_nome := old.colaborador_nome;
    new.colaborador_matricula := old.colaborador_matricula;
    new.almoxarife_id := old.almoxarife_id;
    new.almoxarife_nome := old.almoxarife_nome;
    new.rubrica_path := old.rubrica_path;
    new.rubrica_almox_path := old.rubrica_almox_path;
    new.foto_path := old.foto_path;
    new.foto_motivo := old.foto_motivo;
  end if;
  return new;
end $$;

-- registrar_retirada passa a gravar foto_path / foto_motivo.
-- p = { id, colaborador_id, rubrica_path, foto_path?, foto_motivo?, observacao, itens: [...] }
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

  select * into v_col from public.colaboradores where id = nullif(p->>'colaborador_id','')::uuid;
  if not found then raise exception 'Colaborador não encontrado no efetivo.'; end if;
  if v_rub = '' or v_rub not like 'retiradas/%' then raise exception 'Falta a rubrica do colaborador.'; end if;
  if v_foto is not null and v_foto not like 'retiradas/%' then raise exception 'Foto inválida.'; end if;
  if v_foto is not null then v_motivo := null; end if;
  if v_motivo is not null and v_motivo not in ('recusou', 'indisponivel') then v_motivo := null; end if;
  if jsonb_typeof(v_itens) <> 'array' or jsonb_array_length(v_itens) = 0 then
    raise exception 'Inclua pelo menos um material.';
  end if;
  if jsonb_array_length(v_itens) > 40 then raise exception 'Máximo de 40 materiais por retirada.'; end if;

  select * into v_eu from public.perfis where id = auth.uid();

  insert into public.retiradas (id, colaborador_id, colaborador_nome, colaborador_matricula, colaborador_funcao,
                                almoxarife_id, almoxarife_nome, rubrica_path, rubrica_almox_path, foto_path, foto_motivo, observacao)
  values (v_id, v_col.id, v_col.nome, coalesce(v_col.matricula,''), v_col.funcao,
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

-- Excluir inventário (admin). Apaga a contagem junto (cascade).
create or replace function public.inventario_excluir(p_inv uuid)
returns void language plpgsql security definer set search_path = public as $$
begin
  if not public.ei_eh_admin() then raise exception 'Só o administrador exclui inventário.'; end if;
  delete from public.inventarios where id = p_inv;
  if not found then raise exception 'Inventário não encontrado.'; end if;
end $$;
revoke all on function public.inventario_excluir(uuid) from public, anon;
grant execute on function public.inventario_excluir(uuid) to authenticated;

select (select allowed_mime_types from storage.buckets where id = 'rubricas') as bucket_aceita,
       (select count(*) from information_schema.columns where table_name = 'retiradas' and column_name in ('foto_path','foto_motivo')) as colunas_foto;

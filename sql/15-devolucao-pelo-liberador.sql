-- ============================================================
-- ESTOQUE IGUÁ — 15 — LIBERADOR REGISTRA DEVOLUÇÃO DO QUE ELE LIBEROU
-- ============================================================
-- Decisão do administrador (16/12/2026): o liberador pode registrar a
-- devolução dos empréstimos que ELE liberou. "Virar retirada" e cancelar
-- continuam só com almoxarifado/admin.
-- Rodar uma vez no SQL Editor (depois do 14). Pode rodar de novo.
-- ============================================================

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
  if auth.uid() is null or not public.ei_ativo() then
    raise exception 'Acesso não autorizado.';
  end if;
  select * into v_r from public.retiradas where id = p_id for update;
  if not found or not v_r.emprestimo then raise exception 'Empréstimo não encontrado.'; end if;
  -- liberador registra devolução só do empréstimo que ele mesmo liberou
  if public.ei_eh_liberador() and v_r.almoxarife_id is distinct from auth.uid() then
    raise exception 'Você só registra devolução dos empréstimos que você liberou.';
  end if;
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

select 'ok' as sql_15;

-- ============================================================
-- ESTOQUE IGUÁ — 09 — PAPEL "LIBERADOR"
-- ============================================================
-- Liberador: quem às vezes libera material (encarregados).
--   • registra retiradas (com rubrica do colaborador, foto e a própria rubrica);
--   • vê SÓ as retiradas que ele mesmo registrou;
--   • não vê inventário, não conta, não mexe em cadastro.
-- Os usuários novos são criados pelo app (Usuários → Novo usuário), por
-- convite no e-mail: função "convidar-usuario" no Supabase (Edge Function).
--
-- Rodar uma vez no SQL Editor (depois do 08). Pode rodar de novo.
-- ============================================================

alter table public.perfis drop constraint if exists perfis_papel_check;
alter table public.perfis add constraint perfis_papel_check check (papel in ('admin','almoxarife','liberador'));

create or replace function public.ei_eh_liberador()
returns boolean language sql stable security definer set search_path = public as $$
  select coalesce((select papel = 'liberador' from public.perfis where id = auth.uid()), false);
$$;
revoke all on function public.ei_eh_liberador() from public, anon;
grant execute on function public.ei_eh_liberador() to authenticated;

-- Retiradas: liberador lê só as que ele registrou.
drop policy if exists ret_ler on public.retiradas;
create policy ret_ler on public.retiradas for select to authenticated
  using (public.ei_ativo() and (not public.ei_eh_liberador() or almoxarife_id = auth.uid()));
drop policy if exists itens_ler on public.retirada_itens;
create policy itens_ler on public.retirada_itens for select to authenticated
  using (public.ei_ativo() and (not public.ei_eh_liberador()
         or exists (select 1 from public.retiradas r where r.id = retirada_id and r.almoxarife_id = auth.uid())));

-- Inventário: liberador não vê nem conta.
drop policy if exists inv_ler on public.inventarios;
create policy inv_ler on public.inventarios for select to authenticated using (public.ei_ativo() and not public.ei_eh_liberador());
drop policy if exists invit_ler on public.inventario_itens;
create policy invit_ler on public.inventario_itens for select to authenticated using (public.ei_ativo() and not public.ei_eh_liberador());

create or replace function public.inventario_contar(p_item uuid, p_qtd numeric, p_local text default '', p_obs text default '')
returns jsonb language plpgsql security definer set search_path = public as $$
declare v_st text; v_nome text := public.ei_meu_nome(); v_quando timestamptz := now();
begin
  if not public.ei_ativo() or public.ei_eh_liberador() then raise exception 'Acesso não autorizado.'; end if;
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

create or replace function public.inventario_extra(p_inv uuid, p_desc text, p_un text, p_qtd numeric, p_local text default '', p_obs text default '')
returns uuid language plpgsql security definer set search_path = public as $$
declare v_id uuid;
begin
  if not public.ei_ativo() or public.ei_eh_liberador() then raise exception 'Acesso não autorizado.'; end if;
  if not exists (select 1 from public.inventarios where id = p_inv and status = 'aberto') then raise exception 'Este inventário já foi fechado.'; end if;
  if coalesce(trim(p_desc), '') = '' then raise exception 'Escreva o nome do material.'; end if;
  if p_qtd is null or p_qtd < 0 then raise exception 'Informe a quantidade.'; end if;
  insert into public.inventario_itens (inventario_id, descricao, unidade, categoria, extra, quantidade, local, obs, contado_por_nome, contado_em, ordem)
  values (p_inv, upper(left(trim(p_desc), 200)), lower(coalesce(nullif(trim(p_un), ''), 'un')), 'Fora da lista', true, p_qtd,
          left(coalesce(trim(p_local), ''), 120), left(coalesce(trim(p_obs), ''), 300), public.ei_meu_nome(), now(), 100000)
  returning id into v_id;
  return v_id;
end $$;

create or replace function public.inventario_apagar_extra(p_item uuid)
returns void language plpgsql security definer set search_path = public as $$
begin
  if not public.ei_ativo() or public.ei_eh_liberador() then raise exception 'Acesso não autorizado.'; end if;
  delete from public.inventario_itens t using public.inventarios i
   where t.id = p_item and t.extra and i.id = t.inventario_id and i.status = 'aberto';
end $$;

select pg_get_constraintdef(oid) papeis from pg_constraint where conname = 'perfis_papel_check';

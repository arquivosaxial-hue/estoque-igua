-- ============================================================
-- ESTOQUE IGUÁ — 10 — BAIXA NO SIENGE (fase 3)
-- ============================================================
-- A rotina do escritório (scripts/baixar_sienge.py) pega as retiradas com
-- "Baixa pendente", lança a saída no Sienge (tipo 9 (Retirada de Estoque), documento REQ, CC 39)
-- e devolve o resultado. Usa a MESMA chave de sincronização da leitura
-- (sql/04): só o computador do escritório tem a chave.
--
-- Interruptor: integracao.baixa_desde.
--   null  = baixa DESLIGADA (a rotina não lança nada) ← estado inicial
--   data  = lança as retiradas feitas a partir dessa data
-- Retiradas anteriores à data já estão "dentro" do ajuste do inventário,
-- por isso viram "Não lançar" na hora de ligar (ver o fim do arquivo).
--
-- Rodar uma vez no SQL Editor (depois do 09). Pode rodar de novo.
-- ============================================================

alter table public.integracao add column if not exists baixa_desde date;

create or replace function public.ei_chave_sync_ok(p_chave text)
returns boolean language sql stable security definer set search_path = public as $$
  select coalesce((select chave_hash = encode(extensions.digest(coalesce(p_chave, ''), 'sha256'), 'hex')
                   from public.integracao where id = 1), false);
$$;
revoke all on function public.ei_chave_sync_ok(text) from public, anon, authenticated;

-- Retiradas a lançar: pendentes (ou com erro, para tentar de novo), não
-- canceladas, feitas a partir de baixa_desde. Mais antigas primeiro.
-- p_simular = true: lista mesmo com a baixa desligada (só para conferir; não lança nada).
drop function if exists public.sienge_baixas_pendentes(text);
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
             'data', (r.criado_em at time zone 'America/Sao_Paulo')::date,
             'colaborador', r.colaborador_nome, 'liberado_por', r.almoxarife_nome,
             'itens', (select jsonb_agg(jsonb_build_object('codigo', i.codigo_sienge, 'descricao', i.descricao,
                                                           'unidade', i.unidade, 'quantidade', i.quantidade) order by i.ordem)
                       from public.retirada_itens i where i.retirada_id = r.id))
           order by r.criado_em)
    from public.retiradas r
    where (v_desde is not null or p_simular)
      and r.cancelada_em is null
      and r.sienge_status in ('pendente', 'erro')
      and (v_desde is null or (r.criado_em at time zone 'America/Sao_Paulo')::date >= v_desde)), '[]'::jsonb));
end $$;
revoke all on function public.sienge_baixas_pendentes(text, boolean) from public;
grant execute on function public.sienge_baixas_pendentes(text, boolean) to anon, authenticated;

-- Resultado de uma retirada: 'lancada' (com nº e data do movimento) ou 'erro' (com o motivo).
create or replace function public.sienge_registrar_baixa(p_chave text, p_id uuid, p_status text,
                                                         p_movimento text default null, p_data date default null, p_erro text default null)
returns void language plpgsql security definer set search_path = public as $$
begin
  if not public.ei_chave_sync_ok(p_chave) then
    raise exception 'Chave de sincronização inválida.' using errcode = '28000';
  end if;
  if p_status not in ('lancada', 'erro') then raise exception 'Situação inválida.'; end if;
  update public.retiradas set
    sienge_status      = p_status,
    sienge_movimento   = case when p_status = 'lancada' then left(p_movimento, 40) else sienge_movimento end,
    sienge_data        = case when p_status = 'lancada' then p_data else sienge_data end,
    sienge_responsavel = case when p_status = 'lancada' then 'Rotina automática' else sienge_responsavel end,
    -- lançada depois de cancelada no app (corrida rara): fica o aviso para estornar no Sienge
    sienge_erro        = case when p_status = 'erro' then left(coalesce(p_erro, 'Erro sem detalhe.'), 500)
                              when cancelada_em is not null then 'Cancelada no app, mas já lançada no Sienge: estornar lá.'
                              else null end
  where id = p_id and sienge_status <> 'lancada';
end $$;
revoke all on function public.sienge_registrar_baixa(text, uuid, text, text, date, text) from public;
grant execute on function public.sienge_registrar_baixa(text, uuid, text, text, date, text) to anon, authenticated;

-- O app mostra se a baixa automática está ligada (só a data, nada da chave).
create or replace function public.sienge_baixa_desde()
returns date language sql stable security definer set search_path = public as $$
  select case when public.ei_ativo() then (select baixa_desde from public.integracao where id = 1) end;
$$;
revoke all on function public.sienge_baixa_desde() from public, anon;
grant execute on function public.sienge_baixa_desde() to authenticated;

select (select baixa_desde from public.integracao where id = 1) baixa_desde,
       (select count(*) from public.retiradas where sienge_status = 'pendente' and cancelada_em is null) pendentes;

-- ------------------------------------------------------------
-- LIGAR A BAIXA (só depois de acertar o saldo do CC 39 no Sienge com o
-- inventário). Trocar a data pela do dia seguinte ao ajuste:
--
--   update public.retiradas set sienge_status = 'nao_lancar'
--    where sienge_status in ('pendente','erro') and cancelada_em is null
--      and (criado_em at time zone 'America/Sao_Paulo')::date < date 'AAAA-MM-DD';
--   update public.integracao set baixa_desde = date 'AAAA-MM-DD' where id = 1;
--
-- DESLIGAR:  update public.integracao set baixa_desde = null where id = 1;
-- ------------------------------------------------------------

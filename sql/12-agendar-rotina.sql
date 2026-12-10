-- ============================================================
-- ESTOQUE IGUÁ — 12 — AGENDAR A ROTINA DO SIENGE NA NUVEM
-- ============================================================
-- Chama a Edge Function "rotina-sienge" às 7h, 12h e 17h (horário de
-- Brasília = 10h, 15h e 20h UTC), todos os dias. Cada chamada leva um
-- passe de uso único criado na hora (sql/11).
-- Rodar só depois de testar a função (simulação ok). Pode rodar de novo.
-- ============================================================

select cron.unschedule(jobid) from cron.job where jobname = 'estoque-rotina-sienge';

select cron.schedule('estoque-rotina-sienge', '0 10,15,20 * * *', $cron$
  select net.http_post(
    url := 'https://ghnmmgnpnxisjsjjimul.supabase.co/functions/v1/rotina-sienge',
    headers := jsonb_build_object('Content-Type', 'application/json',
                                  'x-rotina', public.ei_rotina_novo_passe('agendamento')),
    body := '{}'::jsonb,
    timeout_milliseconds := 150000);
$cron$);

select jobid, jobname, schedule, active from cron.job where jobname = 'estoque-rotina-sienge';

-- PARAR:   select cron.unschedule(jobid) from cron.job where jobname = 'estoque-rotina-sienge';
-- VER:     select quando, origem, ok, resumo from public.rotina_execucoes order by quando desc limit 20;

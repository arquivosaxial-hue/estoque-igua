-- ============================================================
-- ESTOQUE IGUÁ — 02 — TRANSFORMA O PRIMEIRO USUÁRIO EM ADMINISTRADOR
-- ============================================================
-- Antes: Supabase → Authentication → Users → Add user → Create new user
--   (e-mail + senha, marque "Auto Confirm User").
-- Depois rode isto trocando o e-mail abaixo pelo seu.
-- Os outros usuários (ex.: Ricardo, almoxarife) você cria do mesmo jeito
-- (Add user). Eles nascem como "almoxarife" BLOQUEADO: libere pelo app,
-- em "Usuários" → Editar → Ativo.
-- ============================================================
update public.perfis
set papel = 'admin', ativo = true, removido_em = null,
    nome = 'Administrador',
    funcao = 'Administração do contrato'
where lower(email) = lower('TROQUE_PELO_SEU_EMAIL');

-- Confira: deve aparecer 1 linha com papel = admin.
select nome, email, papel, ativo from public.perfis order by criado_em;

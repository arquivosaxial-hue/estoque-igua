// Estoque Iguá — Edge Function "convidar-usuario"
// O administrador cria um usuário pelo app (Usuários → Novo usuário)
// e pode definir senha provisória (Usuários → Editar), acao: 'senha'.
// O Supabase manda o e-mail de convite; a pessoa clica, cria a própria
// senha no app e já entra com o papel escolhido.
//
// Segurança:
//  • a chave secreta (service_role) só existe AQUI, no servidor do Supabase
//    (variável automática do Supabase); nunca vai para o app;
//  • quem chama precisa estar logado E ser admin ativo (conferido no banco).
//
// Publicar: Supabase → Edge Functions → Deploy a new function → nome
// "convidar-usuario" → colar este arquivo → Deploy. A conferência de quem
// chama é feita aqui dentro (funciona com as chaves novas sb_publishable_).

import { createClient } from 'npm:@supabase/supabase-js@2';

const SITE = 'https://estoque.frentedigital.app.br/';
const PAPEIS = ['liberador', 'almoxarife', 'admin'];
const CORS = {
  'Access-Control-Allow-Origin': '*',
  'Access-Control-Allow-Headers': 'authorization, x-client-info, apikey, content-type',
  'Access-Control-Allow-Methods': 'POST, OPTIONS',
};
const resposta = (corpo: unknown, status = 200) =>
  new Response(JSON.stringify(corpo), { status, headers: { ...CORS, 'Content-Type': 'application/json' } });

Deno.serve(async (req) => {
  if (req.method === 'OPTIONS') return new Response('ok', { headers: CORS });
  if (req.method !== 'POST') return resposta({ erro: 'Método não permitido.' }, 405);
  try {
    const url = Deno.env.get('SUPABASE_URL')!;
    // chave secreta: a legada (service_role) ou a nova (sb_secret_), as duas são variáveis automáticas
    const segredo = Deno.env.get('SUPABASE_SERVICE_ROLE_KEY')
      || Object.values(JSON.parse(Deno.env.get('SUPABASE_SECRET_KEYS') ?? '{}'))[0] as string;
    const adm = createClient(url, segredo, { auth: { persistSession: false, autoRefreshToken: false } });

    // quem está chamando: token do login no app → precisa ser admin ativo
    const token = (req.headers.get('Authorization') ?? '').replace(/^Bearer\s+/i, '');
    const { data: eu } = token ? await adm.auth.getUser(token) : { data: null };
    if (!eu?.user) return resposta({ erro: 'Entre no app de novo.' }, 401);
    const { data: meu } = await adm.from('perfis').select('papel, ativo').eq('id', eu.user.id).maybeSingle();
    if (meu?.papel !== 'admin' || !meu?.ativo) return resposta({ erro: 'Só o administrador cria usuários.' }, 403);

    const b = await req.json().catch(() => ({}));

    // Senha provisória: o admin define, a pessoa entra e o app obriga a trocar (trocar_senha)
    if (b.acao === 'senha') {
      const id = String(b.id ?? ''), senha = String(b.senha ?? '');
      if (!/^[0-9a-f-]{36}$/.test(id)) return resposta({ erro: 'Usuário inválido.' }, 400);
      if (id === eu.user.id) return resposta({ erro: 'Para a sua própria senha use "Trocar minha senha".' }, 400);
      if (senha.length < 8 || senha.length > 72) return resposta({ erro: 'A senha precisa ter de 8 a 72 caracteres.' }, 400);
      const { data: alvo } = await adm.auth.admin.getUserById(id);
      if (!alvo?.user) return resposta({ erro: 'Usuário não encontrado.' }, 404);
      const { error: eS } = await adm.auth.admin.updateUserById(id, {
        password: senha, email_confirm: true,
        user_metadata: { ...(alvo.user.user_metadata ?? {}), trocar_senha: true },
      });
      if (eS) return resposta({ erro: 'Não consegui definir a senha: ' + eS.message }, 500);
      return resposta({ ok: true });
    }

    const email = String(b.email ?? '').trim().toLowerCase();
    const nome = String(b.nome ?? '').trim().replace(/\s+/g, ' ').slice(0, 120);
    const funcao = String(b.funcao ?? '').trim().slice(0, 80);
    const papel = String(b.papel ?? '');
    if (!/^[^\s@]+@[^\s@]+\.[^\s@]+$/.test(email)) return resposta({ erro: 'E-mail inválido.' }, 400);
    if (nome.length < 3) return resposta({ erro: 'Informe o nome.' }, 400);
    if (!PAPEIS.includes(papel)) return resposta({ erro: 'Escolha o tipo de acesso.' }, 400);

    const { data: conv, error } = await adm.auth.admin.inviteUserByEmail(email, { redirectTo: SITE, data: { nome } });
    if (error) {
      const jaExiste = /already|registered|exists/i.test(error.message);
      return resposta({ erro: jaExiste ? 'Este e-mail já tem acesso ao app.' : 'Não consegui enviar o convite: ' + error.message }, jaExiste ? 409 : 500);
    }
    // o gatilho do banco cria o perfil bloqueado; aqui já sai liberado com o papel escolhido
    const { error: eP } = await adm.from('perfis')
      .upsert({ id: conv.user.id, email, nome, funcao, papel, ativo: true, removido_em: null }, { onConflict: 'id' });
    if (eP) return resposta({ erro: 'Convite enviado, mas não consegui gravar o perfil: ' + eP.message }, 500);
    return resposta({ ok: true, id: conv.user.id });
  } catch (e) {
    return resposta({ erro: 'Erro inesperado: ' + (e instanceof Error ? e.message : String(e)) }, 500);
  }
});

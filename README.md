# Estoque Iguá — Construtora Axial

App de retirada de material com rubrica e controle do almoxarifado do contrato Iguá (CC 39 no Sienge).
Mesmo molde dos outros apps: um `index.html` só, Supabase, GitHub Pages.

**No ar:** https://estoque.frentedigital.app.br (repo `arquivosaxial-hue/estoque-igua`, HTTPS forçado).

- **Almoxarife (Ricardo):** nova retirada (colaborador → materiais → rubrica na tela), histórico, impressão do Reg. 7.5.5 01, estoque, painel.
- **Administrador:** tudo isso + efetivo (importa planilha do RH), materiais (categoria, mínimo), usuários.
- **Sem internet:** a retirada assinada fica guardada no aparelho e sobe sozinha quando o sinal volta.
- **Sienge:** a baixa (movimento tipo 9 (Retirada de Estoque), documento REQ) será feita por uma rotina no computador do escritório (fase 3). A senha do Sienge nunca vai para o app.

Sem a URL do Supabase configurada o app abre em **modo demonstração** (dados só no aparelho; logins `admin` e `ricardo`, senha `demo1234`).
Para testar no computador: `python -m http.server 5520` nesta pasta e abrir http://localhost:5520.

## Instalação (uma vez)

### 1. Supabase
1. Criar o projeto (região São Paulo). Guardar a senha do banco em lugar seguro.
2. **SQL Editor → New query**: colar e rodar, nesta ordem:
   - `sql/01-estrutura.sql` (tabelas, regras de acesso, bucket privado de rubricas)
   - `sql/03-materiais.sql` (271 materiais vindos do Sienge, com código)
3. **Authentication → Users → Add user**: criar o seu usuário (e-mail + senha, marcar *Auto Confirm User*).
4. Rodar `sql/02-primeiro-admin.sql` trocando o e-mail pelo seu.
5. Criar o usuário do Ricardo do mesmo jeito. Todo usuário novo nasce como almoxarife **bloqueado**; o admin libera no app (Usuários → Editar → Ativo).
6. **Authentication → Sign In / Providers**: desligar *Allow new users to sign up* (só o admin cria usuários).

> Feito em 02/12/2026 no projeto `ghnmmgnpnxisjsjjimul`: 01 e 03 rodados, Benedito admin, Ricardo almoxarife. Site URL = https://estoque.frentedigital.app.br.
7. **Authentication → URL Configuration → Site URL**: o endereço do app (ex.: `https://estoque.frentedigital.app.br`).
8. **Project Settings → API Keys**: copiar a URL e a **Publishable key** (`sb_publishable_…`) para o topo do `index.html` (`SUPABASE_URL` e `SUPABASE_KEY`). Nunca a secret/service_role.

### 2. GitHub (conta arquivosaxial-hue)
1. Criar o repositório `estoque-igua` e subir esta pasta.
2. **Settings → Pages → Source: GitHub Actions**.
3. **Settings → Secrets and variables → Actions**: (opcional) secrets `SUPABASE_URL` e `SUPABASE_ANON_KEY`; sem eles o keepalive lê do `index.html`. Variável `SITE_URL` para conferir a versão no ar.
4. Domínio: CNAME `estoque` → `arquivosaxial-hue.github.io` no Cloudflare (nuvem cinza) e **Settings → Pages → Custom domain**.

### 3. Primeiro uso
1. Entrar como admin → **Efetivo** → importar a planilha do RH.
2. **Materiais** → revisar categorias e marcar *Aplicação direta* o que não passa pelo almoxarifado; definir estoque mínimo dos principais.
3. Ricardo entra no celular/tablet → **Minha rubrica** → desenha uma vez.

## Leitura do Sienge (fase 2)
- `sql/04-sienge-leitura.sql`: tabelas `sienge_movimentos` e `sienge_leituras` e a função `sienge_sincronizar()`, que só aceita a **chave de sincronização**.
- `scripts/sincronizar_sienge.py`: lê no Sienge o saldo do CC 39 e as movimentações desde 2025 e manda para o Supabase. Credenciais só no computador do escritório, em `%USERPROFILE%\.axial\` (`sienge.env` e `estoque.env`). Registro em `%USERPROFILE%\.axial\estoque-sync.log`.
- Tarefa agendada do Windows **"Estoque Iguá - ler Sienge"**: 7h, 12h e 17h, hoje só como reserva da leitura (a rotina principal está na nuvem, ver abaixo).
- Trocar a chave: `python scripts/sincronizar_sienge.py --nova-chave` e rodar no SQL Editor o comando que ele mostra.
- O app avisa na tela Estoque se a leitura ficar mais de 2 dias parada.

## Rotina na nuvem (desde 10/12/2026) — baixa + leitura sem o computador do escritório
- Edge Function **`rotina-sienge`** (`supabase/functions/rotina-sienge/index.ts`): faz a baixa (mesmas regras do `baixar_sienge.py`, inclusive tentar de novo as "Erro na baixa") e depois a leitura (igual ao `sincronizar_sienge.py`). "Verify JWT" desligado: a função confere sozinha quem chama.
- Segredos no Supabase (Edge Functions → Secrets): `SIENGE_SUBDOMINIO`, `SIENGE_USUARIO`, `SIENGE_SENHA`.
- `sql/11-rotina-nuvem.sql` (rodado em 10/12/2026): funções aceitam a service_role, passes de uso único (`rotina_passes`), histórico `rotina_execucoes` (90 dias).
- `sql/12-agendar-rotina.sql` (rodado em 10/12/2026): pg_cron **7h, 12h e 17h** (10h, 15h, 20h UTC), todos os dias. Parar/ver: comandos no fim do arquivo.
- Rodar na hora daqui: `python scripts/rotina_nuvem.py` (simulação) ou `--lancar` (de verdade); `--so-leitura` só lê.
- A tarefa do Windows ficou **só com a leitura** (reserva). A baixa pelo Windows foi tirada para nunca rodar junto com a nuvem.

## Baixa no Sienge (fase 3) — LIGADA desde 08/12/2026 (agora pela nuvem)
- `sql/10-baixa-sienge.sql` (rodado em 07/12/2026): funções `sienge_baixas_pendentes()` e `sienge_registrar_baixa()` (mesma chave de sincronização da leitura) e o interruptor `integracao.baixa_desde` (vazio = desligada).
- `scripts/baixar_sienge.py`: pega as retiradas pendentes e lança no Sienge movimento **tipo 9 (Retirada de Estoque), documento REQ, CC 39, nº "EI" + nº da retirada**, na data da retirada. Antes confere código, unidade e saldo no CC 39; o que não passa vira "Erro na baixa" com o motivo. Não lança duas vezes (procura o REQ EI<nº> no Sienge antes). Registro em `%USERPROFILE%\.axial\estoque-baixa.log`.
  - `python scripts/baixar_sienge.py` = **simulação** (não grava nada; lista mesmo com a baixa desligada).
  - `python scripts/baixar_sienge.py --lancar` = lança de verdade (só se `baixa_desde` estiver preenchido).
- Para ligar: 1) acertar no Sienge o saldo do CC 39 pela contagem do inventário; 2) rodar o bloco "LIGAR A BAIXA" do fim do `sql/10` com a data de início (o que é anterior vira "Não lançar"); 3) acompanhar o primeiro `--lancar` e conferir no Sienge; 4) agendar no Windows junto com a leitura.
- O app mostra na tela Retiradas se a baixa está ligada ou desligada.

## Inventário (contagem física)
- `sql/05-inventario.sql` (rodado em 02/12/2026): o admin abre um inventário em **Inventário → Abrir inventário**; o app guarda o saldo do Sienge daquele momento.
- Quem conta digita a quantidade item por item no celular (salva sozinho; sem sinal, guarda no aparelho e envia depois). **Não vê o saldo do sistema**: a coluna nem é liberada para leitura.
- Item achado que não está na lista: botão *Item que não está na lista*.
- **Conferência** (só admin): contado × saldo do Sienge, diferença em quantidade e em R$, planilha CSV e impressão. Depois, *Fechar inventário*.
- O acerto do saldo no Sienge é feito à parte.
- Admin pode **excluir** um inventário (aberto ou fechado) na tela de contagem.

## Foto na retirada
- `sql/06-foto-e-excluir-inventario.sql` (rodado em 02/12/2026): depois da rubrica o app abre a câmera e tira a foto do rosto de quem está recebendo (igual ao app da DTS), para ninguém rubricar pelo outro.
- Não trava a retirada: sem foto, o app pede o motivo (não autorizou / câmera não abriu) e registra.
- Foto em `retiradas/<id>-foto.jpg` no mesmo bucket privado das rubricas; aparece no detalhe da retirada.

## E-mail (esqueci minha senha)
- Resend, domínio próprio do app: `estoque-axial.frentedigital.app.br` (verificado em 02/12/2026; DNS no Cloudflare, somente DNS).
- Supabase → Authentication → Emails → SMTP: `smtp.resend.com`, porta 465, usuário `resend`, senha = API Key do Resend (Sending access), remetente `nao-responda@estoque-axial.frentedigital.app.br`.

## Publicar uma mudança
Trocar `APP_VERSION` no `index.html` **e** `VERSION` no `sw.js` pelo mesmo número (o workflow "Conferir versão" fica vermelho se esquecer).

## Arquivos
- `index.html`, `sw.js`, `manifest.json`, `logo.png`, `icon-*.png`: o app (só estes vão para o ar).
- `sql/`: banco. `scripts/gerar_materiais_sql.py` regenera o `03` a partir de `dados/materiais_sienge.json`.
- `.github/workflows/`: publicar, keepalive (3x/dia), conferir versão.

## Fases
1. ✅ App base, efetivo, retirada com rubrica, impressão Reg. 7.5.5, painel inicial.
2. ✅ Leitura automática do Sienge: saldo do CC 39, entradas por NF, material novo (02/12/2026).
   ✅ Inventário pelo app: contagem às cegas e conferência com o saldo do Sienge (v0.3.0).
3. Baixa automática no Sienge (`POST /stock-movements`, tipo 9/REQ): rotina pronta e testada em simulação (07/12/2026), **desligada** até o saldo do CC 39 ser acertado com o inventário.
4. Ficha de EPI por colaborador, empréstimo de ferramentas, inventário rotativo.

## Empréstimo de material (desde v0.4.21 / sql/13)

- Em **Nova retirada**, escolha **Empréstimo (vai devolver)**. Mesmo fluxo: colaborador, materiais, rubrica e foto. Qualquer usuário pode registrar, inclusive liberadores.
- O empréstimo **não dá baixa no Sienge** (`sienge_status = 'emprestimo'`) e fica **pendente de devolução**, sem prazo.
- Tela **Empréstimos** (botão na tela inicial): o que falta devolver, há quantos dias, e um relatório PDF próprio. O empréstimo fica fora do PDF do Reg. 7.5.5 e do Painel.
- **Registrar devolução**: só almoxarife ou admin, sem rubrica. Pode ser parcial; fica registrado quem recebeu e quando.
- **Não vai voltar → virar retirada**: a parte não devolvida vira consumo e entra na baixa automática (REQ "EI" + nº), com a data do dia em que virou retirada.
- O saldo estimado desconta o que está emprestado (o material não está na prateleira). A coluna "Emprestado" aparece em Estoque, e as exportações Excel/PDF mostram o emprestado na observação.

## Devolução pelo liberador (desde v0.4.26)

O liberador registra a devolução dos empréstimos que **ele mesmo liberou** (Empréstimos →
abrir o empréstimo → "Registrar devolução"). "Virar retirada" e cancelar continuam só com
almoxarifado/admin. Banco: `sql/15-devolucao-pelo-liberador.sql`.

## Empréstimo de material não cadastrado (desde v0.4.25)

No **empréstimo**, se o material não está no estoque do app (ex.: chave Philips sem
cadastro), o liberador toca em "Material não está no estoque: digitar" e escreve o nome,
a quantidade e a unidade. O item fica marcado como "não cadastrado": não mexe no saldo e
nunca vai para a baixa do Sienge, mas a devolução funciona normalmente. Retirada
(consumo) continua só com material cadastrado. O administrador vê na tela inicial o que
está emprestado sem cadastro; se precisar cadastrar no Sienge, o liberador pede a ele.
Banco: `sql/14-emprestimo-material-avulso.sql`.

## Abrir sem internet (desde v0.4.24)

Depois de cada carga com internet, o app guarda no aparelho (`localStorage`, chave `ei_offline_v1`)
o perfil, os colaboradores, os materiais e o que falta baixar no Sienge. Se o app for aberto sem
sinal, ele usa essa cópia, mostra o aviso "modo offline" e deixa fazer retiradas e empréstimos, que
vão para a fila do aparelho (`ei_fila_v1`). Quando a internet volta, confere o login, recarrega as
listas e envia a fila. A cópia é apagada ao sair da conta. Consultas e relatórios continuam precisando de internet.

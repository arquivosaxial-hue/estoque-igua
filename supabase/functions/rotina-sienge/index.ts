// Estoque Iguá — Edge Function "rotina-sienge"
// Faz na nuvem o que os scripts do escritório faziam (scripts/baixar_sienge.py
// e scripts/sincronizar_sienge.py), sem depender do computador ligado:
//   1. BAIXA: retiradas com "Baixa pendente" ou "Erro na baixa" (tenta de novo)
//      viram saída no Sienge — tipo 9 (Retirada de Estoque), documento REQ,
//      CC 39, nº "EI<nº da retirada>", na data da retirada. Antes de lançar
//      confere código, unidade, saldo no CC 39 e se o EI<nº> já existe.
//   2. LEITURA: saldo e movimentações do CC 39 → app (sienge_sincronizar).
// Cada execução fica registrada em rotina_execucoes (o admin vê no app).
//
// Quem pode chamar (a conferência é feita aqui; "Verify JWT" desligado):
//   • cabeçalho x-rotina com um passe de uso único (agendamento ou escritório);
//   • administrador ativo logado no app (Authorization: Bearer <login>).
// Corpo (opcional): { "simular": true, "etapas": ["baixa", "leitura"] }
//   simular = mostra o que faria, sem lançar no Sienge nem gravar no app.
//
// Segredos (Supabase → Edge Functions → Secrets), só aqui no servidor:
//   SIENGE_SUBDOMINIO, SIENGE_USUARIO, SIENGE_SENHA
// A chave secreta do Supabase é variável automática (nunca vai para o app).
//
// Publicar: Supabase → Edge Functions → Deploy a new function → Via editor →
// nome "rotina-sienge" → colar este arquivo → Deploy → em Details desligar
// "Verify JWT with legacy secret" (a conferência é feita aqui dentro).

import { createClient, type SupabaseClient } from 'npm:@supabase/supabase-js@2';

const CC = 39;                 // centro de custo do contrato Iguá
const TIPO_MOV = 9;            // Retirada de Estoque (saída)
const DOCUMENTO = 'REQ';
const PREFIXO = 'EI';          // nº no Sienge = EI + nº da retirada no app
const INICIO = '2025-01-01';   // primeira data lida nas movimentações
const INTERVALO_MS = 350;      // limite do Sienge: 200 consultas/min

const CORS = {
  'Access-Control-Allow-Origin': '*',
  'Access-Control-Allow-Headers': 'authorization, x-client-info, apikey, content-type, x-rotina',
  'Access-Control-Allow-Methods': 'POST, OPTIONS',
};
const resposta = (corpo: unknown, status = 200) =>
  new Response(JSON.stringify(corpo), { status, headers: { ...CORS, 'Content-Type': 'application/json' } });
const dormir = (ms: number) => new Promise((ok) => setTimeout(ok, ms));
const hojeSP = () => new Date().toLocaleDateString('sv-SE', { timeZone: 'America/Sao_Paulo' });
const agoraSP = () => new Date().toLocaleString('pt-BR', { timeZone: 'America/Sao_Paulo' });

// Algumas descrições vêm do Sienge com acento quebrado (AÃ§o -> Aço).
function conserta(s: unknown): string {
  const t = String(s ?? '').trim();
  if (!/[ÃÂ]/.test(t)) return t;
  try {
    const bytes = Uint8Array.from([...t].map((c) => { const n = c.charCodeAt(0); if (n > 255) throw 0; return n; }));
    return new TextDecoder('utf-8', { fatal: true }).decode(bytes);
  } catch { return t; }
}

// deno-lint-ignore no-explicit-any
type Json = any;

class Sienge {
  private base: string;
  private cab: Record<string, string>;
  private ultimo = 0;
  constructor(sub: string, usuario: string, senha: string) {
    this.base = `https://api.sienge.com.br/${sub}/public/api/v1`;
    this.cab = { Authorization: 'Basic ' + btoa(`${usuario}:${senha}`), Accept: 'application/json' };
  }
  private async vez() {
    const espera = INTERVALO_MS - (Date.now() - this.ultimo);
    if (espera > 0) await dormir(espera);
    this.ultimo = Date.now();
  }
  async get(caminho: string, params: Record<string, string | number> = {}): Promise<Json> {
    const url = `${this.base}${caminho}?${new URLSearchParams(Object.entries(params).map(([k, v]) => [k, String(v)]))}`;
    for (let tentativa = 0; tentativa < 3; tentativa++) {
      await this.vez();
      // leitura pode repetir: se o Sienge travar (lentidão passageira), tenta de novo em vez de desistir
      let r: Response;
      try { r = await fetch(url, { headers: this.cab, signal: AbortSignal.timeout(35_000) }); }
      catch (e) {
        if (tentativa === 2) throw new Error(`Sienge não respondeu em ${caminho} (3 tentativas): ${e instanceof Error ? e.message : e}`);
        await dormir(3000);
        continue;
      }
      if (r.status === 429) {
        const ra = Number(r.headers.get('Retry-After') || 65);
        if (ra > 40 || tentativa === 2) throw new Error(`Sienge sem cota agora (429) em ${caminho}`);
        await dormir(ra * 1000);
        continue;
      }
      if (r.status === 401 || r.status === 403) throw new Error(`Sienge recusou o acesso (${r.status}): confira usuário/senha da API ou liberação de IP`);
      if (!r.ok) throw new Error(`Sienge respondeu ${r.status} em ${caminho}`);
      const txt = await r.text();
      return txt ? JSON.parse(txt) : null;
    }
  }
  // junta todas as páginas de uma consulta
  async lista(caminho: string, params: Record<string, string | number> = {}): Promise<Json[]> {
    const out: Json[] = [];
    for (let offset = 0; ; offset += 200) {
      const r = await this.get(caminho, { ...params, limit: 200, offset });
      const itens = Array.isArray(r) ? r : (r?.results ?? []);
      out.push(...itens);
      const total = Array.isArray(r) ? 0 : (r?.resultSetMetadata?.count ?? 0);
      if (!itens.length || offset + 200 >= total) return out;
    }
  }
  // lançamento NÃO é repetido automaticamente (não é idempotente)
  async post(caminho: string, corpo: Json): Promise<{ status: number; corpo: string }> {
    await this.vez();
    const r = await fetch(this.base + caminho, {
      method: 'POST', headers: { ...this.cab, 'Content-Type': 'application/json' },
      body: JSON.stringify(corpo), signal: AbortSignal.timeout(90_000),
    });
    return { status: r.status, corpo: await r.text() };
  }
}

function msgSienge(corpo: string): string {
  try {
    const j = JSON.parse(corpo);
    return j.clientMessage || j.userMessage || j.developerMessage || j.message || corpo.slice(0, 200);
  } catch { return (corpo || '').slice(0, 200); }
}

// ------------------------------------------------------------------ 1. BAIXA
async function baixa(adm: SupabaseClient, s: Sienge, simular: boolean, L: (m: string) => void) {
  const { data: pend, error } = await adm.rpc('sienge_baixas_pendentes', { p_chave: null, p_simular: simular });
  if (error) throw new Error('Supabase (pendentes): ' + error.message);
  const desde: string | null = pend?.baixa_desde ?? null;
  const rets: Json[] = pend?.retiradas ?? [];
  if (!simular && !desde) { L('Baixa DESLIGADA no banco (integracao.baixa_desde vazio). Nada lançado.'); return { lancadas: 0, falhas: 0 }; }
  L(`${simular ? 'SIMULAÇÃO (nada é gravado)' : 'LANÇANDO'}: ${rets.length} retirada(s) pendente(s)${desde ? ` desde ${desde}` : ''}.`);
  if (!rets.length) return { lancadas: 0, falhas: 0 };

  const saldo = new Map<number, { qtd: number; un: string }>();
  for (const i of await s.lista(`/stock-inventories/${CC}/items`)) {
    saldo.set(Number(i.resourceId), { qtd: Number(i.quantity || 0), un: String(i.unitOfMeasure || '').trim() });
  }
  const existentes = new Set<string>();
  const desdeMin = rets.map((r) => r.data).sort()[0];
  for (const m of await s.lista('/inventory-movements', { costCenterId: CC, startDate: desdeMin, endDate: hojeSP() })) {
    const num = String(m.movementNumber || '').trim();
    if (String(m.documentId || '').trim() === DOCUMENTO && m.inputOutput === 'OUTPUT' && num.startsWith(PREFIXO)) existentes.add(num);
  }
  const registrar = async (r: Json, status: string, movimento: string | null = null, data: string | null = null, erro: string | null = null) => {
    if (simular) return;
    const { error: e } = await adm.rpc('sienge_registrar_baixa', { p_chave: null, p_id: r.id, p_status: status, p_movimento: movimento, p_data: data, p_erro: erro });
    if (e) L(`   (não consegui gravar o resultado no app: ${e.message})`);
  };

  let ok = 0, falhas = 0;
  for (const r of rets) {
    const num = `${PREFIXO}${r.numero}`;
    const rotulo = `Retirada nº ${r.numero} (${r.data}, ${r.colaborador})${r.status === 'erro' ? ' [nova tentativa]' : ''}`;
    if (existentes.has(num)) {   // já está no Sienge (ex.: caiu a conexão depois de lançar)
      await registrar(r, 'lancada', `${DOCUMENTO} ${num}`, r.data);
      L(`${rotulo}: já estava no Sienge como ${DOCUMENTO} ${num}.`); ok++; continue;
    }
    // junta itens do mesmo código e confere
    const qtd = new Map<number, number>(), desc = new Map<number, string>(), unApp = new Map<number, string>();
    const problemas: string[] = [];
    for (const i of r.itens ?? []) {
      if (!i.codigo) { problemas.push(`${i.descricao}: sem código do Sienge`); continue; }
      const c = Number(i.codigo);
      qtd.set(c, (qtd.get(c) ?? 0) + Number(i.quantidade));
      desc.set(c, i.descricao); unApp.set(c, String(i.unidade || '').trim().toLowerCase());
    }
    const itens: Json[] = [];
    for (const [c, q] of qtd) {
      const sg = saldo.get(c);
      if (!sg) { problemas.push(`${desc.get(c)} (cód. ${c}): sem saldo no CC ${CC}`); continue; }
      if (unApp.get(c) && sg.un.toLowerCase() !== unApp.get(c)) { problemas.push(`${desc.get(c)} (cód. ${c}): unidade no app '${unApp.get(c)}' e no Sienge '${sg.un}'`); continue; }
      if (q > sg.qtd + 1e-9) { problemas.push(`${desc.get(c)} (cód. ${c}): saldo insuficiente no Sienge (retirou ${q}, tem ${sg.qtd})`); continue; }
      itens.push({ resourceId: c, quantity: Math.round(q * 10000) / 10000, unitOfMeasure: sg.un });
    }
    if (problemas.length) {
      const erro = problemas.join('; ');
      await registrar(r, 'erro', null, null, erro);
      L(`${rotulo}: NÃO lançada — ${erro}`); falhas++; continue;
    }
    const corpo = {
      documentId: DOCUMENTO, movementNumber: num, movementDate: r.data, movementTypeId: TIPO_MOV, costCenterId: CC,
      notes: `Estoque Iguá (app) - retirada nº ${r.numero} - ${r.colaborador} - liberado por ${r.liberado_por}`.slice(0, 500),
      items: itens,
    };
    if (simular) {
      L(`${rotulo}: lançaria ${DOCUMENTO} ${num} com ${itens.length} item(ns): ` + itens.map((x) => `${x.resourceId} ${x.quantity} ${x.unitOfMeasure}`).join(', '));
      for (const x of itens) saldo.get(x.resourceId)!.qtd -= x.quantity;
      ok++; continue;
    }
    const p = await s.post('/stock-movements', corpo);
    if (p.status === 200 || p.status === 201) {
      for (const x of itens) saldo.get(x.resourceId)!.qtd -= x.quantity;
      await registrar(r, 'lancada', `${DOCUMENTO} ${num}`, r.data);
      L(`${rotulo}: lançada no Sienge como ${DOCUMENTO} ${num}.`); ok++;
    } else {
      const erro = `Sienge recusou (${p.status}): ${msgSienge(p.corpo)}`;
      await registrar(r, 'erro', null, null, erro);
      L(`${rotulo}: ${erro}`); falhas++;
    }
  }
  L(`Baixa: ${ok} ${simular ? 'pronta(s) para lançar' : 'lançada(s)'}, ${falhas} com problema.`);
  return { lancadas: ok, falhas };
}

// ---------------------------------------------------------------- 2. LEITURA
async function leitura(adm: SupabaseClient, s: Sienge, simular: boolean, L: (m: string) => void) {
  const saldos = (await s.lista(`/stock-inventories/${CC}/items`)).map((i) => ({
    codigo: i.resourceId, descricao: conserta(i.resourceName), unidade: String(i.unitOfMeasure || '').trim(),
    quantidade: i.quantity || 0, custo_medio: i.averagePrice ?? null,
  }));
  const movs = (await s.lista('/inventory-movements', { costCenterId: CC, startDate: INICIO, endDate: hojeSP() }))
    .filter((m) => m.costCenterId == null || Number(m.costCenterId) === CC)
    .map((m) => ({
      sienge_id: m.id, data: m.movementDate, tipo_id: m.movementTypeId, tipo: conserta(m.movementTypeDescription),
      entrada: m.inputOutput === 'INPUT', documento: String(m.documentId || '').trim(), numero: String(m.movementNumber || '').trim(),
      serie: String(m.series || '').trim(), codigo: m.resourceId, descricao: conserta(m.resourceDescription),
      unidade: String(m.unitOfMeasureSymbol || '').trim(), quantidade: m.movementQuantity || 0, valor: m.movementValue || 0,
      fornecedor: conserta(m.supplierName),
    }));
  const ent = movs.filter((m) => m.entrada).length;
  L(`Leitura: Sienge CC ${CC} com ${saldos.length} itens com saldo, ${movs.length} movimentações (${ent} entradas, ${movs.length - ent} saídas).`);
  if (simular) return { saldos: saldos.length, movimentos: movs.length };
  const { data, error } = await adm.rpc('sienge_sincronizar', { p_chave: null, p_saldos: saldos, p_movimentos: movs });
  if (error) throw new Error('Supabase (sincronizar): ' + error.message);
  L(`Leitura gravada no app: ${JSON.stringify(data)}`);
  return data;
}

// ------------------------------------------------------------------ entrada
Deno.serve(async (req) => {
  if (req.method === 'OPTIONS') return new Response('ok', { headers: CORS });
  if (req.method !== 'POST') return resposta({ erro: 'Método não permitido.' }, 405);
  const url = Deno.env.get('SUPABASE_URL')!;
  const segredo = Deno.env.get('SUPABASE_SERVICE_ROLE_KEY')
    || Object.values(JSON.parse(Deno.env.get('SUPABASE_SECRET_KEYS') ?? '{}'))[0] as string;
  const adm = createClient(url, segredo, { auth: { persistSession: false, autoRefreshToken: false } });

  // quem está chamando
  let origem = '';
  const passe = req.headers.get('x-rotina') ?? '';
  if (/^[0-9a-f]{48}$/.test(passe)) {
    const { data } = await adm.rpc('ei_rotina_usar_passe', { p_passe: passe });
    if (typeof data === 'string' && data) origem = data;
  }
  if (!origem) {
    const token = (req.headers.get('Authorization') ?? '').replace(/^Bearer\s+/i, '');
    const { data: eu } = token.split('.').length === 3 ? await adm.auth.getUser(token) : { data: null };
    if (eu?.user) {
      const { data: p } = await adm.from('perfis').select('nome, papel, ativo').eq('id', eu.user.id).maybeSingle();
      if (p?.papel === 'admin' && p?.ativo) origem = `app (${p.nome})`;
    }
  }
  if (!origem) return resposta({ erro: 'Não autorizado.' }, 401);

  const b = await req.json().catch(() => ({}));
  const simular = b?.simular === true;
  const etapas: string[] = Array.isArray(b?.etapas) ? b.etapas : ['baixa', 'leitura'];
  const linhas: string[] = [];
  const L = (m: string) => { linhas.push(m); console.log(m); };
  L(`${agoraSP()} — rotina chamada por ${origem}${simular ? ' (simulação)' : ''}.`);

  const resultado: Record<string, unknown> = {};
  let ok = true;
  try {
    const sub = Deno.env.get('SIENGE_SUBDOMINIO'), usu = Deno.env.get('SIENGE_USUARIO'), sen = Deno.env.get('SIENGE_SENHA');
    if (!sub || !usu || !sen) throw new Error('Faltam os segredos SIENGE_SUBDOMINIO / SIENGE_USUARIO / SIENGE_SENHA no Supabase.');
    const s = new Sienge(sub, usu, sen);
    // cada etapa é independente: erro na baixa não impede a leitura
    for (const etapa of etapas) {
      try {
        if (etapa === 'baixa') resultado.baixa = await baixa(adm, s, simular, L);
        else if (etapa === 'leitura') resultado.leitura = await leitura(adm, s, simular, L);
      } catch (e) {
        ok = false;
        L(`ERRO na ${etapa}: ${e instanceof Error ? e.message : String(e)}`);
      }
    }
  } catch (e) {
    ok = false;
    L(`ERRO: ${e instanceof Error ? e.message : String(e)}`);
  }
  const resumo = [
    resultado.baixa ? `baixa: ${(resultado.baixa as Json).lancadas} ok, ${(resultado.baixa as Json).falhas} com problema` : '',
    resultado.leitura ? `leitura: ${(resultado.leitura as Json).saldos} saldos` : '',
  ].filter(Boolean).join(' · ') || (ok ? 'nada a fazer' : 'falhou');
  await adm.from('rotina_execucoes').insert({ origem, simulacao: simular, ok, resumo, log: linhas.join('\n') });
  // guarda só os últimos 90 dias
  await adm.from('rotina_execucoes').delete().lt('quando', new Date(Date.now() - 90 * 864e5).toISOString());
  return resposta({ ok, resumo, log: linhas }, ok ? 200 : 500);
});

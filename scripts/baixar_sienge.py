"""Estoque Iguá — baixa no Sienge (fase 3).

Pega no Supabase as retiradas com "Baixa pendente" e lança a saída no Sienge:
movimento tipo 9 (Retirada de Estoque), documento REQ, CC 39, número "EI<nº da retirada>", na data
da retirada. Depois grava no app "Baixado no Sienge" (ou "Erro na baixa", com
o motivo, para conferir; a rotina tenta de novo na próxima vez).

Segurança e cuidados:
  • usa a mesma chave de sincronização da leitura (%USERPROFILE%\\.axial\\estoque.env)
    e o mesmo usuário de API do Sienge (%USERPROFILE%\\.axial\\sienge.env);
  • só lança com --lancar E com a baixa ligada no banco (integracao.baixa_desde);
  • antes de lançar confere: código do Sienge, unidade e saldo no CC 39;
  • não lança duas vezes: procura no Sienge o REQ "EI<nº>" antes de enviar.

Uso:
  python scripts/baixar_sienge.py            # SIMULA: mostra o que lançaria (não grava nada)
  python scripts/baixar_sienge.py --lancar   # lança de verdade (precisa da baixa ligada)
"""
import datetime as dt
import json
import os
import sys
import urllib.error
import urllib.request

AQUI = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, AQUI)
from sienge_api import Sienge, ErroSienge  # noqa: E402
from sincronizar_sienge import CENTRO_CUSTO, config_app, ler_env, PASTA  # noqa: E402

TIPO_MOV = 9           # "Retirada de Estoque" (saída) — o tipo mais usado nas baixas manuais (decisão de 07/12/2026)
DOCUMENTO = "REQ"
PREFIXO = "EI"         # nº do movimento no Sienge = EI + nº da retirada no app
ARQ_LOG = os.path.join(PASTA, "estoque-baixa.log")


def log(msg):
    linha = f"{dt.datetime.now():%Y-%m-%d %H:%M:%S}  {msg}"
    print(linha)
    try:
        with open(ARQ_LOG, "a", encoding="utf-8") as f:
            f.write(linha + "\n")
    except OSError:
        pass


def rpc(nome, args):
    url, publishable = config_app()
    req = urllib.request.Request(f"{url}/rest/v1/rpc/{nome}", data=json.dumps(args).encode(), method="POST", headers={
        "apikey": publishable, "Authorization": f"Bearer {publishable}", "Content-Type": "application/json"})
    try:
        with urllib.request.urlopen(req, timeout=60) as r:
            txt = r.read().decode()
            return json.loads(txt) if txt else None
    except urllib.error.HTTPError as e:
        raise RuntimeError(f"Supabase respondeu {e.code} em {nome}: {e.read().decode()[:300]}") from None


def msg_sienge(corpo):
    try:
        j = json.loads(corpo)
        return j.get("clientMessage") or j.get("userMessage") or j.get("developerMessage") or j.get("message") or corpo[:200]
    except (ValueError, AttributeError):
        return (corpo or "")[:200]


def req_ja_lancados(s, desde):
    """{'EI70': [ids…]} dos REQ desta rotina já existentes no Sienge (CC 39) desde a data."""
    out = {}
    for m in s.lista("/inventory-movements", costCenterId=CENTRO_CUSTO, startDate=desde, endDate=dt.date.today().isoformat()):
        num = (m.get("movementNumber") or "").strip()
        if (m.get("documentId") or "").strip() == DOCUMENTO and m.get("inputOutput") == "OUTPUT" and num.startswith(PREFIXO):
            out.setdefault(num, []).append(m.get("id"))
    return out


def main():
    lancar = "--lancar" in sys.argv
    chave = ler_env().get("ESTOQUE_CHAVE_SYNC")
    if not chave:
        log("ERRO: falta ESTOQUE_CHAVE_SYNC em estoque.env.")
        return 1
    try:
        pend = rpc("sienge_baixas_pendentes", {"p_chave": chave, "p_simular": not lancar})
    except (RuntimeError, urllib.error.URLError) as e:
        log(f"ERRO ao ler as retiradas: {e}")
        return 1
    desde, rets = pend.get("baixa_desde"), pend.get("retiradas") or []
    if lancar and not desde:
        log("Baixa DESLIGADA no banco (integracao.baixa_desde vazio). Nada lançado.")
        return 0
    modo = "LANÇANDO" if lancar else "SIMULAÇÃO (nada é gravado)"
    log(f"{modo}: {len(rets)} retirada(s) pendente(s){f' desde {desde}' if desde else ''}.")
    if not rets:
        return 0

    try:
        s = Sienge()
        saldo = {}
        for i in s.lista(f"/stock-inventories/{CENTRO_CUSTO}/items"):
            saldo[i["resourceId"]] = {"qtd": float(i.get("quantity") or 0), "un": (i.get("unitOfMeasure") or "").strip()}
        existentes = req_ja_lancados(s, min(r["data"] for r in rets))
    except ErroSienge as e:
        log(f"ERRO ao ler o Sienge: {e}")
        return 1

    def registrar(r, status, movimento=None, data=None, erro=None):
        if lancar:
            rpc("sienge_registrar_baixa", {"p_chave": chave, "p_id": r["id"], "p_status": status,
                                           "p_movimento": movimento, "p_data": data, "p_erro": erro})

    ok = falhas = 0
    for r in rets:
        num = f"{PREFIXO}{r['numero']}"
        rotulo = f"Retirada nº {r['numero']} ({r['data']}, {r['colaborador']})"
        if r.get("status") == "erro":   # deu erro antes: tenta de novo toda vez (o saldo pode ter entrado no Sienge)
            rotulo += " [nova tentativa]"
        if num in existentes:   # já está no Sienge (ex.: caiu a internet depois de lançar)
            registrar(r, "lancada", f"{DOCUMENTO} {num}", r["data"])
            log(f"{rotulo}: já estava no Sienge como {DOCUMENTO} {num}.")
            ok += 1
            continue
        # junta itens do mesmo código e confere
        qtd, desc, un_app = {}, {}, {}
        problemas = []
        for i in r["itens"] or []:
            if not i.get("codigo"):
                problemas.append(f"{i['descricao']}: sem código do Sienge")
                continue
            c = int(i["codigo"])
            qtd[c] = qtd.get(c, 0) + float(i["quantidade"])
            desc[c], un_app[c] = i["descricao"], (i.get("unidade") or "").strip().lower()
        itens = []
        for c, q in qtd.items():
            sg = saldo.get(c)
            if not sg:
                problemas.append(f"{desc[c]} (cód. {c}): sem saldo no CC {CENTRO_CUSTO}")
                continue
            if un_app[c] and sg["un"].lower() != un_app[c]:
                problemas.append(f"{desc[c]} (cód. {c}): unidade no app '{un_app[c]}' e no Sienge '{sg['un']}'")
                continue
            if q > sg["qtd"] + 1e-9:
                problemas.append(f"{desc[c]} (cód. {c}): saldo insuficiente no Sienge (retirou {q:g}, tem {sg['qtd']:g})")
                continue
            itens.append({"resourceId": c, "quantity": round(q, 4), "unitOfMeasure": sg["un"]})
        if problemas:
            erro = "; ".join(problemas)
            registrar(r, "erro", erro=erro)
            log(f"{rotulo}: NÃO lançada — {erro}")
            falhas += 1
            continue
        corpo = {
            "documentId": DOCUMENTO, "movementNumber": num, "movementDate": r["data"],
            "movementTypeId": TIPO_MOV, "costCenterId": CENTRO_CUSTO,
            "notes": f"Estoque Iguá (app) - retirada nº {r['numero']} - {r['colaborador']} - liberado por {r['liberado_por']}"[:500],
            "items": itens,
        }
        if not lancar:
            log(f"{rotulo}: lançaria {DOCUMENTO} {num} com {len(itens)} item(ns): " +
                ", ".join(f"{x['resourceId']} {x['quantity']:g} {x['unitOfMeasure']}" for x in itens))
            for x in itens:
                saldo[x["resourceId"]]["qtd"] -= x["quantity"]
            ok += 1
            continue
        status, resp = s.post("/stock-movements", corpo)
        if status in (200, 201):
            for x in itens:
                saldo[x["resourceId"]]["qtd"] -= x["quantity"]
            registrar(r, "lancada", f"{DOCUMENTO} {num}", r["data"])
            log(f"{rotulo}: lançada no Sienge como {DOCUMENTO} {num}.")
            ok += 1
        else:
            erro = f"Sienge recusou ({status}): {msg_sienge(resp)}"
            registrar(r, "erro", erro=erro)
            log(f"{rotulo}: {erro}")
            falhas += 1
    log(f"Fim: {ok} {'lançada(s)' if lancar else 'pronta(s) para lançar'}, {falhas} com problema.")
    return 0


if __name__ == "__main__":
    sys.exit(main() or 0)

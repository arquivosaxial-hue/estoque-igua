"""Estoque Iguá — leitura do Sienge (fase 2).

Lê no Sienge o saldo do almoxarifado (CC 39) e as movimentações de estoque,
e manda para o Supabase pela função sienge_sincronizar() (sql/04).

Credenciais, todas só neste computador, em %USERPROFILE%\\.axial\\:
  sienge.env   usuário de API do Sienge (o mesmo do custo do contrato)
  estoque.env  ESTOQUE_CHAVE_SYNC = chave de sincronização (gerada com --nova-chave)
A URL do Supabase e a chave publishable são lidas do index.html (já são públicas).

Uso:
  python scripts/sincronizar_sienge.py               # sincroniza
  python scripts/sincronizar_sienge.py --teste       # só lê o Sienge e mostra o resumo
  python scripts/sincronizar_sienge.py --nova-chave  # gera chave nova e mostra o SQL do hash
"""
import datetime as dt
import hashlib
import json
import os
import re
import secrets
import sys
import urllib.error
import urllib.request

AQUI = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, AQUI)
from sienge_api import Sienge, ErroSienge  # noqa: E402

CENTRO_CUSTO = 39
INICIO = "2025-01-01"          # primeira data procurada nas movimentações
PASTA = os.path.join(os.path.expanduser("~"), ".axial")
ARQ_ENV = os.path.join(PASTA, "estoque.env")
ARQ_LOG = os.path.join(PASTA, "estoque-sync.log")


def log(msg):
    linha = f"{dt.datetime.now():%Y-%m-%d %H:%M:%S}  {msg}"
    print(linha)
    try:
        with open(ARQ_LOG, "a", encoding="utf-8") as f:
            f.write(linha + "\n")
    except OSError:
        pass


def conserta(s):
    """Algumas descrições vêm do Sienge com acento quebrado (AÃ§o -> Aço)."""
    s = (s or "").strip()
    if "Ã" in s or "Â" in s:
        try:
            return s.encode("latin-1").decode("utf-8")
        except UnicodeError:
            return s
    return s


def config_app():
    html = open(os.path.join(AQUI, "..", "index.html"), encoding="utf-8").read()
    url = re.search(r"const SUPABASE_URL = '([^']+)'", html).group(1)
    chave = re.search(r"const SUPABASE_KEY = '([^']+)'", html).group(1)
    return url, chave


def ler_env():
    d = {}
    if os.path.exists(ARQ_ENV):
        for linha in open(ARQ_ENV, encoding="utf-8"):
            k, sep, v = linha.strip().partition("=")
            if sep:
                d[k.strip()] = v.strip()
    return d


def nova_chave():
    chave = secrets.token_urlsafe(32)
    d = ler_env()
    d["ESTOQUE_CHAVE_SYNC"] = chave
    os.makedirs(PASTA, exist_ok=True)
    with open(ARQ_ENV, "w", encoding="utf-8") as f:
        f.write("# Estoque Iguá — chave de sincronização com o Supabase. NÃO compartilhar.\n")
        for k, v in d.items():
            f.write(f"{k}={v}\n")
    h = hashlib.sha256(chave.encode()).hexdigest()
    print(f"Chave nova gravada em {ARQ_ENV}.\nRode no SQL Editor do Supabase:\n")
    print("insert into public.integracao (id, chave_hash) values (1, '%s')\n"
          "on conflict (id) do update set chave_hash = excluded.chave_hash, criado_em = now();" % h)


def ler_sienge():
    s = Sienge()
    saldos = []
    for i in s.lista(f"/stock-inventories/{CENTRO_CUSTO}/items"):
        saldos.append({
            "codigo": i.get("resourceId"),
            "descricao": conserta(i.get("resourceName")),
            "unidade": (i.get("unitOfMeasure") or "").strip(),
            "quantidade": i.get("quantity") or 0,
            "custo_medio": i.get("averagePrice"),
        })
    movs = []
    for m in s.lista("/inventory-movements", costCenterId=CENTRO_CUSTO,
                     startDate=INICIO, endDate=dt.date.today().isoformat()):
        if m.get("costCenterId") not in (None, CENTRO_CUSTO):
            continue
        movs.append({
            "sienge_id": m.get("id"),
            "data": m.get("movementDate"),
            "tipo_id": m.get("movementTypeId"),
            "tipo": conserta(m.get("movementTypeDescription")),
            "entrada": m.get("inputOutput") == "INPUT",
            "documento": (m.get("documentId") or "").strip(),
            "numero": (m.get("movementNumber") or "").strip(),
            "serie": (m.get("series") or "").strip(),
            "codigo": m.get("resourceId"),
            "descricao": conserta(m.get("resourceDescription")),
            "unidade": (m.get("unitOfMeasureSymbol") or "").strip(),
            "quantidade": m.get("movementQuantity") or 0,
            "valor": m.get("movementValue") or 0,
            "fornecedor": conserta(m.get("supplierName")),
        })
    return saldos, movs


def enviar(saldos, movs, chave_sync):
    url, publishable = config_app()
    corpo = json.dumps({"p_chave": chave_sync, "p_saldos": saldos, "p_movimentos": movs}).encode()
    req = urllib.request.Request(f"{url}/rest/v1/rpc/sienge_sincronizar", data=corpo, method="POST", headers={
        "apikey": publishable, "Authorization": f"Bearer {publishable}", "Content-Type": "application/json"})
    try:
        with urllib.request.urlopen(req, timeout=120) as r:
            return json.loads(r.read().decode())
    except urllib.error.HTTPError as e:
        raise RuntimeError(f"Supabase respondeu {e.code}: {e.read().decode()[:300]}") from None


def main():
    if "--nova-chave" in sys.argv:
        return nova_chave()
    try:
        saldos, movs = ler_sienge()
    except ErroSienge as e:
        log(f"ERRO ao ler o Sienge: {e}")
        return 1
    ent = sum(1 for m in movs if m["entrada"])
    log(f"Sienge CC {CENTRO_CUSTO}: {len(saldos)} itens com saldo, {len(movs)} movimentações ({ent} entradas, {len(movs) - ent} saídas).")
    if "--teste" in sys.argv:
        return 0
    chave = ler_env().get("ESTOQUE_CHAVE_SYNC")
    if not chave:
        log(f"ERRO: falta ESTOQUE_CHAVE_SYNC em {ARQ_ENV}. Rode com --nova-chave.")
        return 1
    try:
        r = enviar(saldos, movs, chave)
    except (RuntimeError, urllib.error.URLError) as e:
        log(f"ERRO ao gravar no Supabase: {e}")
        return 1
    log(f"Supabase ok: {r}")
    return 0


if __name__ == "__main__":
    sys.exit(main() or 0)

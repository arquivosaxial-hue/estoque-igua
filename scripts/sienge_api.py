"""Cliente da API do Sienge (leitura e lançamento de movimento de estoque). Credenciais em %USERPROFILE%/.axial/sienge.env."""
import base64
import json
import os
import time
import urllib.error
import urllib.parse
import urllib.request

ARQUIVO = os.path.join(os.path.expanduser("~"), ".axial", "sienge.env")
INTERVALO = {"rest": 0.35, "bulk": 3.2}   # limites do Sienge: 200/min (REST) e 20/dia (bulk-data)


class ErroSienge(Exception):
    def __init__(self, codigo, caminho):
        super().__init__(f"Sienge respondeu {codigo} em {caminho}")
        self.codigo = codigo


def _credenciais():
    dados = {}
    with open(ARQUIVO, encoding="utf-8") as f:
        for linha in f:
            chave, sep, valor = linha.rstrip("\r\n").partition("=")
            if sep:
                dados[chave] = valor
    return dados


class Sienge:
    def __init__(self):
        c = _credenciais()
        token = base64.b64encode(f"{c['SIENGE_USUARIO']}:{c['SIENGE_SENHA']}".encode()).decode()
        self._cab = {"Authorization": f"Basic {token}", "Accept": "application/json"}
        self._base = f"https://api.sienge.com.br/{c['SIENGE_SUBDOMINIO']}/public/api"
        self._ultimo = {"rest": 0.0, "bulk": 0.0}

    def _get(self, tipo, caminho, params):
        espera = INTERVALO[tipo] - (time.time() - self._ultimo[tipo])
        if espera > 0:
            time.sleep(espera)
        url = f"{self._base}{caminho}?{urllib.parse.urlencode(params or {}, doseq=True)}"
        for tentativa in range(4):
            self._ultimo[tipo] = time.time()
            try:
                with urllib.request.urlopen(urllib.request.Request(url, headers=self._cab), timeout=180) as r:
                    return json.loads(r.read().decode("utf-8") or "null")
            except urllib.error.HTTPError as e:
                retorno = int(e.headers.get("Retry-After") or 65)
                if e.code == 429 and retorno > 120:
                    raise ErroSienge(f"429 (cota esgotada, libera em {retorno / 3600:.1f} h)", caminho) from None
                if e.code == 429 and tentativa < 3:
                    time.sleep(retorno)
                    continue
                raise ErroSienge(e.code, caminho) from None

    def lista(self, caminho, **params):
        """Junta todas as páginas de uma consulta REST."""
        out, offset = [], 0
        while True:
            r = self._get("rest", "/v1" + caminho, {**params, "limit": 200, "offset": offset})
            itens = r.get("results", []) if isinstance(r, dict) else (r or [])
            out += itens
            total = (r.get("resultSetMetadata") or {}).get("count", 0) if isinstance(r, dict) else 0
            offset += 200
            if not itens or offset >= total:
                return out

    def item(self, caminho, **params):
        return self._get("rest", "/v1" + caminho, params)

    def bulk(self, caminho, **params):
        r = self._get("bulk", "/bulk-data/v1" + caminho, params)
        return r.get("data", []) if isinstance(r, dict) else (r or [])

    def post(self, caminho, corpo):
        """POST /v1<caminho>. Devolve (status, corpo). Não repete automaticamente: lançamento não é idempotente."""
        espera = INTERVALO["rest"] - (time.time() - self._ultimo["rest"])
        if espera > 0:
            time.sleep(espera)
        self._ultimo["rest"] = time.time()
        req = urllib.request.Request(f"{self._base}/v1{caminho}", data=json.dumps(corpo).encode("utf-8"), method="POST",
                                     headers={**self._cab, "Content-Type": "application/json"})
        try:
            with urllib.request.urlopen(req, timeout=120) as r:
                return r.status, r.read().decode("utf-8", "replace")
        except urllib.error.HTTPError as e:
            return e.code, e.read().decode("utf-8", "replace")

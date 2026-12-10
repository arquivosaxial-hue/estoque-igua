"""Estoque Iguá — dispara a rotina do Sienge NA NUVEM (Edge Function rotina-sienge).

Serve para testar ou rodar na hora, daqui do escritório. Pede um passe de uso
único ao banco com a chave de sincronização (%USERPROFILE%\.axial\estoque.env)
e chama a função. Quem fala com o Sienge é a nuvem, não este computador.

Uso:
  python scripts/rotina_nuvem.py               # SIMULA (mostra o que faria, não grava nada)
  python scripts/rotina_nuvem.py --lancar      # roda de verdade (baixa + leitura)
  python scripts/rotina_nuvem.py --so-leitura  # só a leitura (com --lancar grava no app)
  python scripts/rotina_nuvem.py --sem-passe   # teste: chamada sem passe deve ser recusada
"""
import json
import os
import sys
import urllib.error
import urllib.request

AQUI = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, AQUI)
from sincronizar_sienge import config_app, ler_env  # noqa: E402


def post(url, corpo, cab, timeout=170):
    req = urllib.request.Request(url, data=json.dumps(corpo).encode(), method="POST",
                                 headers={"Content-Type": "application/json", **cab})
    try:
        with urllib.request.urlopen(req, timeout=timeout) as r:
            return r.status, r.read().decode()
    except urllib.error.HTTPError as e:
        return e.code, e.read().decode()


def main():
    url, publishable = config_app()
    cab = {}
    if "--sem-passe" not in sys.argv:
        chave = ler_env().get("ESTOQUE_CHAVE_SYNC")
        st, txt = post(f"{url}/rest/v1/rpc/rotina_passe", {"p_chave": chave},
                       {"apikey": publishable, "Authorization": f"Bearer {publishable}"}, 60)
        if st != 200:
            print(f"Não consegui o passe ({st}): {txt[:300]}")
            return 1
        cab["x-rotina"] = json.loads(txt)
    corpo = {"simular": "--lancar" not in sys.argv}
    if "--so-leitura" in sys.argv:
        corpo["etapas"] = ["leitura"]
    st, txt = post(f"{url}/functions/v1/rotina-sienge", corpo, cab)
    try:
        j = json.loads(txt)
        print(f"HTTP {st} · {j.get('resumo') or j.get('erro')}")
        for linha in j.get("log") or []:
            print("  " + linha)
    except ValueError:
        print(f"HTTP {st}: {txt[:500]}")
    return 0 if st == 200 else 1


if __name__ == "__main__":
    sys.exit(main())

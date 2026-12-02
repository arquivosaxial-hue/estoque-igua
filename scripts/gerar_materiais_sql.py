"""Gera sql/03-materiais.sql a partir de dados/materiais_sienge.json.

O JSON vem da API do Sienge (só leitura): insumos que já tiveram saída
tipo 99 (REQ) no CC 19, entradas no CC 39 e o saldo atual do CC 39.

Classificação inicial (o admin corrige depois pelo app):
  - unidade vb, t, m3, m2  -> "Aplicação direta" (não é almoxarifado)
  - palavras de EPI        -> "EPI"
  - palavras de ferramenta -> "Ferramenta"
  - resto                  -> "Consumo"

Uso: python -I scripts/gerar_materiais_sql.py   (da pasta estoque-igua)
"""
import json
import os
import re
import unicodedata

RAIZ = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
DIRETA = {"vb", "t", "m3", "m2"}
EPI = r"cinta ergon|luva|oculos|capacete|botina|bota|protetor|mascara|respirador|abafador|colete|cinto|talabarte|avental|perneira|mangote|uniforme|camisa|calca|jaleco|capa de chuva|bone|touca|creme|filtro solar|protecao"
FERRAMENTA = r"\bpa\b|enxada|marreta|martelo|trena|desempenadeira|picareta|alicate|chave|serrote|colher de pedreiro|nivel|esquadro|talhadeira|ponteiro|carrinho|alavanca|cavadeira|enxadao|machado|foice|serra|furadeira|esmerilhadeira|rastelo|ancinho|balde|broxa|rolo|pincel|espatula|regua|prumo|tesoura|escova|vassoura|rodo"


def sem_acento(s):
    return "".join(c for c in unicodedata.normalize("NFD", s.lower()) if unicodedata.category(c) != "Mn")


def categoria(m):
    if (m.get("unidade") or "").lower() in DIRETA:
        return "Aplicação direta"
    d = sem_acento(m.get("descricao") or "")
    if re.search(EPI, d):
        return "EPI"
    if re.search(FERRAMENTA, d):
        return "Ferramenta"
    return "Consumo"


def conserta(s):
    """Algumas descrições vêm do Sienge com acento quebrado (AÃ§o -> Aço)."""
    if "Ã" in s or "Â" in s:
        try:
            return s.encode("latin-1").decode("utf-8")
        except UnicodeError:
            return s
    return s


def q(s):
    return "'" + str(s).replace("'", "''") + "'"


def num(v):
    return "null" if v is None else repr(float(v))


def main():
    with open(os.path.join(RAIZ, "dados", "materiais_sienge.json"), encoding="utf-8") as f:
        dados = json.load(f)
    linhas = []
    for m in dados:
        if not m.get("descricao"):
            continue
        m["descricao"] = conserta(m["descricao"])
        cat = categoria(m)
        linhas.append(
            f"  ({int(m['codigo'])}, {q(m['descricao'].strip())}, {q((m.get('unidade') or 'un').lower())}, "
            f"{q(cat)}, {'false' if cat == 'Aplicação direta' else 'true'}, {num(m.get('saldo_cc39'))}, {num(m.get('custo_medio'))})"
        )
    sql = (
        "-- ============================================================\n"
        "-- ESTOQUE IGUÁ — 03 — MATERIAIS INICIAIS (gerado por scripts/gerar_materiais_sql.py)\n"
        "-- Fonte: API do Sienge em 01/12/2026 — insumos com saída 99 no CC 19,\n"
        "-- entradas no CC 39 e saldo do CC 39. Código = id do insumo no Sienge.\n"
        "-- Rodar depois do 01. Pode rodar de novo: não sobrescreve o que o admin\n"
        "-- já ajustou (categoria, mínimo), só atualiza saldo e custo médio.\n"
        "-- ============================================================\n"
        "insert into public.materiais (codigo_sienge, descricao, unidade, categoria, almoxarifado, saldo_sienge, custo_medio)\nvalues\n"
        + ",\n".join(linhas)
        + "\non conflict (codigo_sienge) do update\n"
        "  set saldo_sienge = excluded.saldo_sienge, custo_medio = excluded.custo_medio, saldo_lido_em = now();\n\n"
        "update public.materiais set saldo_lido_em = now() where saldo_lido_em is null;\n"
        "select categoria, count(*) from public.materiais group by 1 order by 1;\n"
    )
    with open(os.path.join(RAIZ, "sql", "03-materiais.sql"), "w", encoding="utf-8", newline="\n") as f:
        f.write(sql)
    from collections import Counter
    print(len(linhas), "materiais", Counter(categoria(m) for m in dados if m.get("descricao")))


if __name__ == "__main__":
    main()

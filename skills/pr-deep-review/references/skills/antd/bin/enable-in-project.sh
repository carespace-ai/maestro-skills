#!/usr/bin/env bash
# skills/universal/antd/bin/enable-in-project.sh
# Ativa a skill antd dentro de um repositório que usa Ant Design, para que ela
# viaje junto com o repo (OpenHands Cloud, outros devs, outros harnesses).
#
# O que faz (idempotente — rodar de novo atualiza os blocos, não duplica):
#   1. copia SKILL.md + references/ para <repo>/.agents/skills/antd/ e
#      <repo>/.claude/skills/antd/ (cópia, não symlink: o OpenHands Cloud não
#      enxerga ~/Work/ai-env);
#   2. acrescenta ao <repo>/.openhands/setup.sh o install do CLI + os exports;
#   3. acrescenta ao <repo>/AGENTS.md uma linha com a versão do antd detectada;
#   4. mostra o diff. Não faz commit no repo de destino.
#
# Uso:
#   enable-in-project.sh <caminho-do-repo>

set -euo pipefail

ANTD_CLI_VERSION="6.6.6"

BEGIN_MARK=">>> antd skill (ai-env) >>>"
END_MARK="<<< antd skill (ai-env) <<<"

SKILL_SRC="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

if [ $# -ne 1 ] || [ ! -d "$1" ]; then
  echo "Uso: $(basename "$0") <caminho-do-repo>" >&2
  exit 2
fi
REPO="$(cd "$1" && pwd)"

# ─── Versão do antd do projeto ────────────────────────────────────────────────
detect_antd_version() {
  local v
  v="$(cd "$REPO" && node -p "require('antd/package.json').version" 2>/dev/null || true)"
  if [ -z "$v" ] && [ -f "$REPO/package.json" ]; then
    v="$(node -p "const p=require('$REPO/package.json');
      (p.dependencies||{}).antd||(p.devDependencies||{}).antd||(p.peerDependencies||{}).antd||''" \
      2>/dev/null || true)"
  fi
  echo "${v:-não detectada (rode node -p \"require('antd/package.json').version\")}"
}
ANTD_VERSION="$(detect_antd_version)"

# ─── Bloco entre marcadores: substitui no lugar ou acrescenta no fim ──────────
# upsert_block <arquivo> <prefixo-de-comentário> <sufixo-de-comentário> <conteúdo>
upsert_block() {
  local file="$1" pre="$2" post="$3" body="$4" tmp block
  block="$(printf '%s %s%s\n%s\n%s %s%s' "$pre" "$BEGIN_MARK" "$post" "$body" "$pre" "$END_MARK" "$post")"
  touch "$file"
  if grep -qF "$BEGIN_MARK" "$file"; then
    tmp="$(mktemp)"
    BLOCK="$block" awk -v b="$BEGIN_MARK" -v e="$END_MARK" '
      index($0, b) { print ENVIRON["BLOCK"]; skip = 1; next }
      skip && index($0, e) { skip = 0; next }
      !skip { print }
    ' "$file" > "$tmp"
    cat "$tmp" > "$file"
    rm -f "$tmp"
  else
    [ -s "$file" ] && [ -n "$(tail -c1 "$file")" ] && echo >> "$file"
    [ -s "$file" ] && echo >> "$file"
    printf '%s\n' "$block" >> "$file"
  fi
}

# ─── 1. Copiar a skill ────────────────────────────────────────────────────────
for dest in "$REPO/.agents/skills/antd" "$REPO/.claude/skills/antd"; do
  rm -rf "$dest"
  mkdir -p "$dest"
  cp "$SKILL_SRC/SKILL.md" "$dest/SKILL.md"
  cp -R "$SKILL_SRC/references" "$dest/references"
done

# ─── 2. .openhands/setup.sh ───────────────────────────────────────────────────
SETUP="$REPO/.openhands/setup.sh"
mkdir -p "$(dirname "$SETUP")"
[ -f "$SETUP" ] || printf '#!/usr/bin/env bash\n' > "$SETUP"
upsert_block "$SETUP" "#" "" "npm i -g @ant-design/cli@${ANTD_CLI_VERSION} >/dev/null 2>&1 \\
  || echo \"antd: falha ao instalar @ant-design/cli; use npx -y @ant-design/cli@${ANTD_CLI_VERSION}\" >&2
export NO_UPDATE_CHECK=1
export ANTD_NO_AUTO_REPORT=1"
chmod +x "$SETUP"

# ─── 3. AGENTS.md ─────────────────────────────────────────────────────────────
upsert_block "$REPO/AGENTS.md" "<!--" " -->" \
  "Ant Design: use a skill antd; versão do projeto: ${ANTD_VERSION}; prefira --format markdown"

# ─── 4. Diff ──────────────────────────────────────────────────────────────────
echo "antd skill ativada em $REPO (antd ${ANTD_VERSION}, CLI ${ANTD_CLI_VERSION})"
if git -C "$REPO" rev-parse --is-inside-work-tree >/dev/null 2>&1; then
  git -C "$REPO" status --short -- .agents/skills/antd .claude/skills/antd .openhands/setup.sh AGENTS.md
  git -C "$REPO" --no-pager diff -- .openhands/setup.sh AGENTS.md
  for f in .openhands/setup.sh AGENTS.md; do
    if [ -z "$(git -C "$REPO" ls-files -- "$f")" ]; then
      (cd "$REPO" && git --no-pager diff --no-index -- /dev/null "$f") || true
    fi
  done
  echo "Nada foi commitado. Revise e faça o commit no repo de destino."
else
  echo "(não é repositório git — sem diff)"
fi

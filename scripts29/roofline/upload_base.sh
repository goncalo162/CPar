#!/bin/bash
set -euo pipefail

# Envia a versão base do MD (pasta base/ ao lado deste script) para o cluster,
# numa pasta à parte: REMOTE_DIR/roofline_base (não mexe no src/ nem no Makefile do projeto).
#
# Uso (no Mac):
#   ./upload_base.sh            # envia base/src/MD.cpp, base/Makefile, base/inputdata.txt
#   ./upload_base.sh --close    # fecha a ligação SSH partilhada
#
# Usa o mesmo .env do projeto (pg63963_pg63522/.env): KEY, USER_HOST, PART_REMOTE_DIR.

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJ="$HERE/../../pg63963_pg63522"
set -a; source "$PROJ/.env"; set +a

REMOTE_COMMON_DIR="/projects/F202500010HPCVLABUMINHO"
REMOTE_DIR="$REMOTE_COMMON_DIR/${PART_REMOTE_DIR#/}/roofline_base"

CM_SOCK="$HOME/.ssh/cm-$(printf '%s' "$USER_HOST" | cksum | cut -d' ' -f1)"
SSH_OPTS=(-i "$KEY" -o "ControlPath=$CM_SOCK")
ssh_run() { ssh -x "${SSH_OPTS[@]}" "$USER_HOST" "$@"; }
scp_run() { scp "${SSH_OPTS[@]}" "$@"; }
ensure_connection() {
    ssh "${SSH_OPTS[@]}" -O check "$USER_HOST" >/dev/null 2>&1 && return 0
    rm -f "$CM_SOCK"
    ssh -x "${SSH_OPTS[@]}" -o ControlMaster=yes -o ControlPersist="${CM_PERSIST:-2h}" "$USER_HOST" true
}

if [[ "${1:-}" == "--close" ]]; then
    ssh "${SSH_OPTS[@]}" -O exit "$USER_HOST" 2>/dev/null && echo "Ligação SSH fechada." \
        || echo "Não havia ligação SSH aberta."
    exit 0
fi

FILES=("src/MD.cpp" "Makefile" "inputdata.txt")

for f in "${FILES[@]}"; do
    [[ -f "$HERE/base/$f" ]] || { echo "Erro: ficheiro local em falta: $HERE/base/$f" >&2; exit 1; }
done

ensure_connection
ssh_run "mkdir -p '$REMOTE_DIR/src'"
for f in "${FILES[@]}"; do
    echo "  base/$f  ->  $REMOTE_DIR/$f"
    scp_run -p "$HERE/base/$f" "$USER_HOST:$REMOTE_DIR/$f"
done
echo "Envio concluído (${#FILES[@]} ficheiro(s))."

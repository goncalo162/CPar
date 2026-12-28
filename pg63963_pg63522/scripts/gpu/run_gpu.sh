#!/bin/bash
set -euo pipefail

# Corre o job GPU no Deucalion a partir do Mac e traz os resultados.
# Mesmo esquema do run_benchmark.sh: .env, ligação SSH partilhada (password 1x),
# sbatch, espera pelo fim do job e copia gpu_<JOBID>/ para o Mac.
#
# Uso (na raiz do projeto):
#   scripts/gpu/run_gpu.sh              # submete e traz os resultados
#   scripts/gpu/run_gpu.sh --u          # envia antes src_gpu/, Makefile, inputdata.txt e scripts
#   NRUNS=5 scripts/gpu/run_gpu.sh      # nº de runs (por defeito 10)
#   METRICAS=all scripts/gpu/run_gpu.sh # + nsys e ncu  (METRICAS="all --picos" para os picos)
#   JOB_SCRIPT=scripts/gpu/varre_k.sh scripts/gpu/run_gpu.sh --u   # outro job (varredura de K)
#   scripts/gpu/run_gpu.sh --get 12345  # só traz os resultados de um job já feito
#
# Resultados: resultados_gpu/gpu_<JOBID>/  (no Mac)

UPDATE=0; GET=""
while (( $# )); do
    case "$1" in
        --u|-u|--update) UPDATE=1 ;;
        --get) shift; GET="${1:?uso: --get <JOBID>}" ;;
        -h|--help) sed -n '4,16p' "$0"; exit 0 ;;
        *) echo "Argumento desconhecido: $1 (usa --u, --get ou --help)" >&2; exit 1 ;;
    esac
    shift
done

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
set -a; source "$ROOT/.env"; set +a   # KEY, USER_HOST, PART_REMOTE_DIR

REMOTE_COMMON_DIR="/projects/F202500010HPCVLABUMINHO"
REMOTE_DIR="$REMOTE_COMMON_DIR/${PART_REMOTE_DIR#/}"

CM_SOCK="$HOME/.ssh/cm-$(printf '%s' "$USER_HOST" | cksum | cut -d' ' -f1)"
SSH_OPTS=(-i "$KEY" -o "ControlPath=$CM_SOCK")
ssh_run() { ssh -x "${SSH_OPTS[@]}" "$USER_HOST" "$@"; }
scp_run() { scp "${SSH_OPTS[@]}" "$@"; }
ensure_connection() {
    ssh "${SSH_OPTS[@]}" -O check "$USER_HOST" >/dev/null 2>&1 && return 0
    rm -f "$CM_SOCK"
    ssh -x "${SSH_OPTS[@]}" -o ControlMaster=yes -o ControlPersist="${CM_PERSIST:-2h}" "$USER_HOST" true
}
cd "$ROOT"

JOB_SCRIPT="${JOB_SCRIPT:-scripts/gpu/job_gpu.sh}"
LOCAL_DIR="resultados_gpu"
POLL_INTERVAL=15
NRUNS="${NRUNS:-10}"
mkdir -p "$LOCAL_DIR"

ensure_connection

traz() {   # copia gpu_<JOB>/ e os logs do slurm para o Mac
    local j="$1"
    scp_run -r "$USER_HOST:$REMOTE_DIR/gpu_$j" "$LOCAL_DIR/" 2>/dev/null \
        || echo "AVISO: não há gpu_$j/ no cluster"
    scp_run "$USER_HOST:$REMOTE_DIR/out.o$j" "$USER_HOST:$REMOTE_DIR/err.e$j" "$LOCAL_DIR/gpu_$j/" 2>/dev/null || true
    echo "== resultados em $LOCAL_DIR/gpu_$j/"
    [ -f "$LOCAL_DIR/gpu_$j/resumo.txt" ] && cat "$LOCAL_DIR/gpu_$j/resumo.txt"
}

if [[ -n "$GET" ]]; then traz "$GET"; exit 0; fi

# ---- 0. update opcional (reaproveita o upload_files.sh) ----
if (( UPDATE )); then
    echo "== A enviar os ficheiros da GPU (--u) =="
    FILES=("Makefile" "inputdata.txt" "$JOB_SCRIPT")
    while IFS= read -r f; do FILES+=("$f"); done < <(cd "$ROOT" && ls src_gpu/* 2>/dev/null)
    [ -f scripts/gpu/getMetricas.sh ] && FILES+=("scripts/gpu/getMetricas.sh")
    bash "$ROOT/scripts/upload_files.sh" "${FILES[@]}"
fi

# ---- 1. submeter ----
echo "== A submeter o job GPU =="
JOB_ID=$(ssh_run "cd '$REMOTE_DIR' && METRICAS='${METRICAS:-}' GPU_VARS='${GPU_VARS:-}' sbatch --export=ALL --parsable $JOB_SCRIPT $NRUNS" | cut -d';' -f1)
[[ "$JOB_ID" =~ ^[0-9]+$ ]] || { echo "Erro: não consegui obter o ID do job: $JOB_ID"; exit 1; }
echo "Job submetido: $JOB_ID"

# ---- 2. esperar ----
while true; do
    ensure_connection
    STATE=$(ssh_run "squeue --job $JOB_ID --noheader --format=%T 2>/dev/null" || true)
    [[ -z "$STATE" ]] && break
    echo "  Estado: $STATE ($(date +%H:%M:%S))"
    sleep "$POLL_INTERVAL"
done
STATE=$(ssh_run "sacct -j $JOB_ID --noheader --format=State | head -n1 | xargs" || true)
echo "== Job terminado com estado: ${STATE:-desconhecido} =="

# ---- 3. trazer ----
traz "$JOB_ID"
if [[ "$STATE" == "FAILED" || "$STATE" == "TIMEOUT" || "$STATE" == CANCELLED* ]]; then
    echo "AVISO: o job não terminou bem ($STATE). Vê $LOCAL_DIR/gpu_$JOB_ID/err.e$JOB_ID"
    exit 1
fi

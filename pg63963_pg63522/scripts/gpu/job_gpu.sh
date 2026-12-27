#!/bin/bash
#SBATCH -A f202500010hpcvlabuminhog
#SBATCH -p normal-a100-40
#SBATCH -t 00:20:00
#SBATCH --nodes=1
#SBATCH --ntasks=1
#SBATCH --gpus=1
#SBATCH --cpus-per-task=8
#SBATCH --output=out.o%j
#SBATCH --error=err.e%j

# Job GPU (corre NO CLUSTER via sbatch, lançado pelo scripts/gpu/run_gpu.sh).
# Compila o md da GPU, corre-o NRUNS vezes e guarda tudo em gpu_<JOBID>/.
#
# Conta, partição e módulo iguais aos do gpu.sh do ACA_TP (já testados no Deucalion,
# nó gnx516: A100-SXM4-40GB, driver 580, CUDA 13.0). Outras versões: ml spider CUDA
#
# Uso: sbatch scripts/gpu/job_gpu.sh [NRUNS]
#      METRICAS=all sbatch --export=ALL scripts/gpu/job_gpu.sh 10

set -uo pipefail

NRUNS="${1:-${NRUNS:-10}}"
EXE="${EXE:-md_gpu}"            # alvo do Makefile para a versão GPU
INPUT="inputdata.txt"
REF="compare/reference_full.txt" # output por passo da Fase 1 (referência)
OUT="gpu_${SLURM_JOB_ID:-local}"

ml CUDA/11.8.0
mkdir -p "$OUT"

# ---------------- INFO ----------------
{
echo "data:      $(date)"
echo "nó:        $(hostname)"
echo "job:       ${SLURM_JOB_ID:-local}"
echo "nvcc:      $(nvcc --version | tail -1)"
echo "gpu:       $(nvidia-smi --query-gpu=name,memory.total,clocks.max.sm,driver_version --format=csv,noheader)"
echo "md5 src:   $(md5sum src_gpu/* 2>/dev/null | tr '\n' ' ')"
echo "NVFLAGS:   $(grep '^NVFLAGS' Makefile)"
echo "nruns:     $NRUNS"
} | tee "$OUT/info.txt"

# ---------------- COMPILAR ----------------
make -s "$EXE" > "$OUT/build.txt" 2>&1 || { echo "ERRO na compilação"; cat "$OUT/build.txt"; exit 1; }

# ---------------- CORRER ----------------
# 1 corrida de aquecimento (descartada): contexto CUDA, caches do driver
./"$EXE" < "$INPUT" > /dev/null 2>&1

echo "run,tempo_total_s" > "$OUT/tempos.csv"
for r in $(seq 1 "$NRUNS"); do
    s=$(date +%s.%N)
    ./"$EXE" < "$INPUT" > "$OUT/stdout_$r.txt" 2>&1
    e=$(date +%s.%N)
    t=$(echo "$e - $s" | bc -l)
    echo "$r,$t" >> "$OUT/tempos.csv"
    printf "  run %2d: %.4f s\n" "$r" "$t"
done

# média, melhor, pior, mediana (tempo de parede do processo inteiro)
tail -n +2 "$OUT/tempos.csv" | cut -d, -f2 | sort -g | awk '
  {t[NR]=$1; s+=$1}
  END { n=NR; med = (n%2) ? t[(n+1)/2] : (t[n/2]+t[n/2+1])/2;
        printf "média:   %.4f s\nmelhor:  %.4f s\npior:    %.4f s\nmediana: %.4f s\n", s/n, t[1], t[n], med }' \
  | tee "$OUT/resumo.txt"

# ficheiros de output da simulação (da última run), para validação
cp -f cp_average.txt cp_output.txt "$OUT/" 2>/dev/null

# ---------------- VALIDAR ----------------
# Reaproveita o valida_casas.sh se existir no cluster; senão compara o cp_average.txt à mão.
if [ -x scripts/valida_casas.sh ]; then
    bash scripts/valida_casas.sh "$OUT/cp_output.txt" "$REF" > "$OUT/validacao.txt" 2>&1
    tail -3 "$OUT/validacao.txt"
fi

# ---------------- MÉTRICAS ----------------
# METRICAS="" (por defeito) -> só tempos | METRICAS="--sem-ncu" -> + nsys | METRICAS="all" -> nsys + ncu
# Extra: METRICAS="all --picos --energia"   (ver scripts/gpu/getMetricas.sh)
if [ -n "${METRICAS:-}" ]; then
    OPTS="${METRICAS/all/}"
    bash scripts/gpu/getMetricas.sh "$EXE" "$OUT" $OPTS 2>&1 | tee "$OUT/metricas_log.txt"
fi

echo "== resultados em $OUT/"

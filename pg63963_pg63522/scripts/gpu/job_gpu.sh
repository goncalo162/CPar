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
REF="compare/reference.csv"      # médias esperadas (mesma referência do valida_casas.sh)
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
# -B: compila sempre neste nó, mesmo que já exista um executável feito noutro sítio
# GPU_VARS: variáveis extra para o make (ex: GPU_VARS="TERCEIRA_LEI=1 K_POR_PART=8")
GPU_VARS="${GPU_VARS:-}"
echo "GPU_VARS:   $GPU_VARS"
make -B -s "$EXE" $GPU_VARS > "$OUT/build.txt" 2>&1 || { echo "ERRO na compilação"; cat "$OUT/build.txt"; exit 1; }

# ---------------- CORRER ----------------
# 1 corrida de aquecimento (descartada): contexto CUDA, caches do driver
./"$EXE" < "$INPUT" > /dev/null 2>&1

echo "run,tempo_total_s" > "$OUT/tempos.csv"
for r in $(seq 1 "$NRUNS"); do
    s=$(date +%s.%N)
    ./"$EXE" < "$INPUT" > "$OUT/stdout_$r.txt" 2>&1
    e=$(date +%s.%N)
    t=$(awk -v a="$s" -v b="$e" 'BEGIN{printf "%.6f", b-a}')
    echo "$r,$t" >> "$OUT/tempos.csv"
    printf "  run %2d: %.4f s\n" "$r" "$t"
done

# tempos internos do md_gpu (linhas chave=valor no stderr): mediana de cada um
python3 -I - "$OUT" "$NRUNS" <<'PY' | tee "$OUT/tempos_internos.txt"
import sys, statistics as st, re
out, n = sys.argv[1], int(sys.argv[2])
v = {}
for r in range(1, n + 1):
    for line in open(f"{out}/stdout_{r}.txt", errors="replace"):
        m = re.match(r"\s*(tempo_\w+)=\s*([0-9.eE+-]+)", line)
        if m: v.setdefault(m.group(1), []).append(float(m.group(2)))
if not v: print("AVISO: o md_gpu não imprimiu linhas tempo_*=  (ver prompt, passo 0.4)")
for k, xs in v.items():
    print(f"{k:24} mediana {st.median(xs):.6f} s   (min {min(xs):.6f}, max {max(xs):.6f}, n={len(xs)})")
PY

# média, melhor, pior, mediana (tempo de parede do processo inteiro)
tail -n +2 "$OUT/tempos.csv" | cut -d, -f2 | sort -g | awk '
  {t[NR]=$1; s+=$1}
  END { n=NR; med = (n%2) ? t[(n+1)/2] : (t[n/2]+t[n/2+1])/2;
        printf "média:   %.4f s\nmelhor:  %.4f s\npior:    %.4f s\nmediana: %.4f s\n", s/n, t[1], t[n], med }' \
  | tee "$OUT/resumo.txt"

# ficheiros de output da simulação (da última run), para validação
cp -f cp_average.txt cp_output.txt "$OUT/" 2>/dev/null

# ---------------- VALIDAR ----------------
# Mesma regra do valida_casas.sh (casas decimais, máx. 12) sobre o cp_average.txt,
# contra compare/reference.csv. (O valida_casas.sh corre do Mac em nós ARM; aqui é inline.)
python3 -I - "$OUT/cp_average.txt" "$REF" <<'PY' 2>&1 | tee "$OUT/validacao.txt"
import csv, sys
from decimal import Decimal
avg_file, ref_file = sys.argv[1:3]
MAX_CASAS = 12
names = ["Total Time (s)", "T (K)", "P (Pa)", "PV/nT (J/(mol K))", "Z", "V (m^3)", "N"]
tokens = None
for line in open(avg_file, errors="replace"):
    t = line.split()
    if len(t) == 7:
        try: [float(x) for x in t]; tokens = t
        except ValueError: pass
if tokens is None: sys.exit("ERRO: não encontrei a linha de médias no cp_average.txt")
got = dict(zip(names, tokens))
ref = {row["field"].strip(): row["expected"].strip() for row in csv.DictReader(open(ref_file, newline=""))}
def casas(s):
    s = s.lower().lstrip("+-"); exp = 0
    if "e" in s: s, e = s.split("e"); exp = int(e)
    return (len(s.split(".")[1]) if "." in s else 0), exp
ok = True
for name in names:
    if name not in ref: continue
    g, r = got[name], ref[name]; (cg, eg), (cr, er) = casas(g), casas(r)
    x = min(cg, cr); exige = MAX_CASAS if x >= MAX_CASAS else max(x - 1, 0)
    tol = Decimal(0) if x == 0 else Decimal(1).scaleb(-exige + min(eg, er))
    diff = abs(Decimal(g) - Decimal(r)); st = "OK" if diff <= tol else "FALHA"; ok &= st == "OK"
    print(f"{name:20} {g:>18} {r:>18} dif {float(diff):.3e} tol {float(tol):.1e}  {st}")
print("==> VALIDAÇÃO OK" if ok else "==> VALIDAÇÃO FALHOU")
PY

# ---------------- MÉTRICAS ----------------
# METRICAS="" (por defeito) -> só tempos | METRICAS="--sem-ncu" -> + nsys | METRICAS="all" -> nsys + ncu
# Extra: METRICAS="all --picos --energia"   (ver scripts/gpu/getMetricas.sh)
if [ -n "${METRICAS:-}" ]; then
    OPTS="${METRICAS/all/}"
    bash scripts/gpu/getMetricas.sh "$EXE" "$OUT" $OPTS 2>&1 | tee "$OUT/metricas_log.txt"
fi

echo "== resultados em $OUT/"

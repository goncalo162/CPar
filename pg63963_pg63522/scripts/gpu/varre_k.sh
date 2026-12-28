#!/bin/bash
#SBATCH -A f202500010hpcvlabuminhog
#SBATCH -p normal-a100-40
#SBATCH -t 00:15:00
#SBATCH --nodes=1
#SBATCH --ntasks=1
#SBATCH --gpus=1
#SBATCH --cpus-per-task=8
#SBATCH --output=out.o%j
#SBATCH --error=err.e%j

# Varredura de K (threads por partícula no forcas_paralelo_j; K=1 é o kernel da v0).
# Para cada K: compila, corre NRUNS vezes (+1 de aquecimento), valida e mede 1 lançamento
# com o ncu. Uso, a partir do Mac:
#   JOB_SCRIPT=scripts/gpu/varre_k.sh scripts/gpu/run_gpu.sh --u
# Saída: gpu_<JOBID>/varre_k.csv (e uma pasta k<K>/ por valor).

set -uo pipefail
NRUNS="${1:-10}"
KS="${KS:-1 4 8 16 32}"
RAIZ="$PWD"
OUT="$RAIZ/gpu_${SLURM_JOB_ID:-local}"
ml CUDA/11.8.0
mkdir -p "$OUT"
{ echo "data: $(date)"; echo "nó: $(hostname)"; echo "nruns: $NRUNS"
  nvidia-smi --query-gpu=name,clocks.max.sm,driver_version --format=csv,noheader
  md5sum src_gpu/MD.cu; } | tee "$OUT/info.txt"

NCU_M=launch__waves_per_multiprocessor,sm__warps_active.avg.pct_of_peak_sustained_active
NCU_M+=,sm__throughput.avg.pct_of_peak_sustained_elapsed,launch__registers_per_thread,gpu__time_duration.sum

for K in $KS; do
    D="$OUT/k$K"; mkdir -p "$D"
    make -B -s md_gpu SO_FORCAS=1 TEMPOS_KERNEL=1 K_POR_PART="$K" > "$D/build.txt" 2>&1 || { echo "ERRO na compilação (K=$K)"; cat "$D/build.txt"; exit 1; }
    mv md_gpu "$D/"
    cd "$D"      # os cp_*.txt de cada K ficam na sua pasta
    ./md_gpu < "$RAIZ/inputdata.txt" > /dev/null 2>&1
    for r in $(seq 1 "$NRUNS"); do
        ./md_gpu < "$RAIZ/inputdata.txt" > /dev/null 2> "tempos_$r.txt" || echo "ERRO: K=$K run $r"
    done
    ncu --launch-skip 20 --launch-count 1 --metrics "$NCU_M" --csv --page raw --print-units base \
        --log-file ncu.csv ./md_gpu < "$RAIZ/inputdata.txt" > ncu_stdout.txt 2>&1
    rm -f md_gpu
    cd "$RAIZ"
done

python3 -I - "$OUT" "$RAIZ/compare" $KS <<'PY' | tee "$OUT/resumo.txt"
import csv, glob, re, statistics as st, sys
from decimal import Decimal
out, comp, ks = sys.argv[1], sys.argv[2], sys.argv[3:]
NOMES = ["Total Time (s)", "T (K)", "P (Pa)", "PV/nT (J/(mol K))", "Z", "V (m^3)", "N"]

def casas(s):
    s = s.lower().lstrip("+-"); e = 0
    if "e" in s: s, e = s.split("e"); e = int(e)
    return (len(s.split(".")[1]) if "." in s else 0), e

def valida(d):      # mesma regra do job_gpu.sh
    got = dict(zip(NOMES, open(f"{d}/cp_average.txt").read().splitlines()[1].split()))
    ok = True
    for row in csv.DictReader(open(f"{comp}/reference.csv")):
        g, r = got[row["field"].strip()], row["expected"].strip()
        (cg, eg), (cr, er) = casas(g), casas(r); x = min(cg, cr)
        exige = 12 if x >= 12 else max(x - 1, 0)
        tol = Decimal(0) if x == 0 else Decimal(1).scaleb(-exige + min(eg, er))
        ok &= abs(Decimal(g) - Decimal(r)) <= tol
    return ok

def desvios(d):     # maior desvio absoluto nos 201 passos: T, P, KE, PE
    a, b = ([l.split() for l in open(f)][-201:] for f in (f"{d}/cp_output.txt", f"{comp}/reference_full.txt"))
    return [max(abs(float(x[c]) - float(y[c])) for x, y in zip(a, b)) for c in (1, 2, 3, 4)]

def ncu(d):
    linhas = [r for r in csv.reader(open(f"{d}/ncu.csv")) if r and not r[0].startswith("==")]
    h = next(i for i, r in enumerate(linhas) if "Kernel Name" in r)
    v = dict(zip(linhas[h], linhas[h + 2]))
    return [v[m].replace(",", "") for m in ("Kernel Name", "launch__waves_per_multiprocessor",
        "sm__warps_active.avg.pct_of_peak_sustained_active", "sm__throughput.avg.pct_of_peak_sustained_elapsed",
        "launch__registers_per_thread", "gpu__time_duration.sum")]

with open(f"{out}/varre_k.csv", "w", newline="") as f:
    w = csv.writer(f)
    w.writerow("K,threads,blocos,kernel,waves,ocup_alc_pct,compute_sol_pct,regs,ncu_tempo_ns,tempo_kernel_s,tempo_ciclo_s,ciclo_min_s,ciclo_max_s,nruns,validacao,dT,dP,dKE,dPE".split(","))
    for k in ks:
        d, t = f"{out}/k{k}", {}
        for a in glob.glob(f"{d}/tempos_*.txt"):
            for c, x in re.findall(r"^(tempo_\w+)=([0-9.]+)", open(a).read(), re.M): t.setdefault(c, []).append(float(x))
        try: m = ncu(d)
        except Exception as e: print(f"AVISO: ncu falhou em K={k}: {e!r}"); m = ["?"] + ["nan"] * 5
        c, n = t["tempo_ciclo_s"], 5000 * int(k)
        w.writerow([k, n, (n + 255) // 256, m[0].split("(")[0], *m[1:], f"{st.median(t['tempo_kernel_forcas_s']):.6f}",
                    f"{st.median(c):.6f}", min(c), max(c), len(c), "PASS" if valida(d) else "FAIL", *(f"{x:.2e}" for x in desvios(d))])
print(open(f"{out}/varre_k.csv").read())
PY

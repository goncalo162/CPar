#!/bin/bash
#SBATCH -A f202500010hpcvlabuminhog
#SBATCH -p normal-a100-40
#SBATCH -t 00:10:00
#SBATCH --nodes=1
#SBATCH --ntasks=1
#SBATCH --gpus=1
#SBATCH --cpus-per-task=8
#SBATCH --output=out.o%j
#SBATCH --error=err.e%j

# v2 (controlo), v3div (só a divisão curta) e v3 (divisão curta + s = 2*i6 - 1) no mesmo job,
# com as corridas alternadas. (No job 2383204 chamavam-se v2, v3 e v3b.) Uso, a partir do Mac:
#   JOB_SCRIPT=scripts/gpu/compara_v3.sh NRUNS=20 scripts/gpu/run_gpu.sh --u
# Saída em gpu_<JOBID>/<variante>/: tempos, cp_*.txt, SASS, ncu e nsys (getMetricas.sh).

set -uo pipefail
NRUNS="${1:-20}"
RAIZ="$PWD"; IN="$RAIZ/inputdata.txt"
OUT="gpu_${SLURM_JOB_ID:-local}"
# outro script pode definir VARIANTES e OPC e fazer source deste (ver compara_v4.sh)
if [ -z "${VARIANTES:-}" ]; then
    VARIANTES="v2 v3div v3"
    declare -A OPC=([v2]="DIV_IEEE=1 TEMPOS_KERNEL=1" [v3div]="S_I4=1 TEMPOS_KERNEL=1" [v3]="TILE=0 TEMPOS_KERNEL=1")
fi
ml CUDA/11.8.0
mkdir -p "$OUT"
{ echo "data: $(date)"; echo "nó: $(hostname)"; echo "nruns: $NRUNS (alternadas)"
  nvidia-smi --query-gpu=name,clocks.max.sm,driver_version --format=csv,noheader; md5sum src_gpu/MD.cu; } | tee "$OUT/info.txt"

for V in $VARIANTES; do
    mkdir -p "$OUT/$V/src_gpu"; cp Makefile "$OUT/$V/"; cp src_gpu/MD.cu "$OUT/$V/src_gpu/"
    ( cd "$OUT/$V" && make -B md_gpu ${OPC[$V]} > build.txt 2>&1 && cuobjdump -sass md_gpu > sass.txt ) &
done; wait
for V in $VARIANTES; do [ -x "$OUT/$V/md_gpu" ] || { echo "ERRO na compilação de $V"; cat "$OUT/$V/build.txt"; exit 1; }; done

for r in $(seq 0 "$NRUNS"); do for V in $VARIANTES; do      # a corrida 0 é aquecimento
    ( cd "$OUT/$V" && ./md_gpu < "$IN" 2>&1 > /dev/null | grep '^tempo_' > "t_$r.txt"; cp cp_output.txt "o_$r.txt"; cp cp_average.txt "m_$r.txt"; cp cp_traj.xyz "x_$r.txt" )
done; done
for V in $VARIANTES; do rm "$OUT/$V/"[tomx]_0.txt; done

python3 -I - "$OUT" "$RAIZ/compare" $VARIANTES <<'PY' | tee "$OUT/resumo.txt"
import csv, glob, re, statistics as st, sys
from decimal import Decimal
out, comp, vs = sys.argv[1], sys.argv[2], sys.argv[3:]
NOMES = ["Total Time (s)", "T (K)", "P (Pa)", "PV/nT (J/(mol K))", "Z", "V (m^3)", "N"]
def casas(s):
    s = s.lower().lstrip("+-"); e = 0
    if "e" in s: s, e = s.split("e"); e = int(e)
    return (len(s.split(".")[1]) if "." in s else 0), e
for v in vs:
    d = f"{out}/{v}"; t = {}
    for a in glob.glob(f"{d}/t_*.txt"):
        for c, x in re.findall(r"^(tempo_\w+)=([0-9.]+)", open(a).read(), re.M): t.setdefault(c, []).append(float(x))
    print(f"== {v}")
    for c, x in t.items(): print(f"  {c:24} mediana {st.median(x):.6f} s (min {min(x):.6f}, max {max(x):.6f}, n={len(x)})")
    got = dict(zip(NOMES, open(f"{d}/cp_average.txt").read().splitlines()[1].split())); ok = True
    for row in csv.DictReader(open(f"{comp}/reference.csv")):      # mesma regra do job_gpu.sh
        n = row["field"].strip(); g, r = got[n], row["expected"].strip()
        (cg, eg), (cr, er) = casas(g), casas(r); x = min(cg, cr)
        exige = 12 if x >= 12 else max(x - 1, 0)
        tol = Decimal(0) if x == 0 else Decimal(1).scaleb(-exige + min(eg, er)); dif = abs(Decimal(g) - Decimal(r))
        if dif > tol: ok = False
        if dif: print(f"  {n}: {g} contra {r}, dif {dif:.1e}, tol {tol:.0e} {'FALHA' if dif > tol else 'ok'}")
    print("  VALIDAÇÃO", "PASS" if ok else "FAIL")
    a, b = ([l.split() for l in open(f)][-201:] for f in (f"{d}/cp_output.txt", f"{comp}/reference_full.txt"))
    print("  maior desvio nos 201 passos:", ", ".join(f"{n} {max(abs(float(x[c]) - float(y[c])) for x, y in zip(a, b)):.2e}" for c, n in enumerate(("t", "T", "P", "KE", "PE")) if c))
    R = [[l.split() for l in open(f)][-201:] for f in glob.glob(f"{d}/o_*.txt")]      # variação entre corridas
    print("  variação entre corridas (max - min):", ", ".join(f"{n} {max(max(float(r[p][c]) for r in R) - min(float(r[p][c]) for r in R) for p in range(201)):.2e}" for c, n in enumerate(("t", "T", "P", "KE", "PE")) if c),
          "| médias diferentes:", len({open(f).read() for f in glob.glob(f"{d}/m_*.txt")}))
PY

for V in ${COM_METRICAS:-${VARIANTES#* }}; do      # a 1.ª variante é o controlo, já medido noutro job
    KERNELS=forcas_ bash scripts/gpu/getMetricas.sh "$OUT/$V/md_gpu" "$OUT/$V" > "$OUT/$V/metricas_log.txt" 2>&1
done
for V in $VARIANTES; do      # instruções por par (não estão no getMetricas.sh)
    ncu -k regex:forcas_ --launch-skip 20 --launch-count 1 --csv --page raw --print-units base \
        --metrics smsp__thread_inst_executed.sum,smsp__inst_executed.sum,gpu__time_duration.sum,sm__pipe_fp64_cycles_active.avg.pct_of_peak_sustained_active,smsp__sass_thread_inst_executed_op_dadd_pred_on.sum,smsp__sass_thread_inst_executed_op_dmul_pred_on.sum,smsp__sass_thread_inst_executed_op_dfma_pred_on.sum,smsp__inst_executed_op_shared_ld.sum,smsp__inst_executed_op_shared_st.sum,smsp__inst_executed_op_global_red.sum,l1tex__data_bank_conflicts_pipe_lsu_mem_shared.sum,smsp__average_warps_issue_stalled_barrier_per_issue_active.ratio,smsp__average_warps_issue_stalled_short_scoreboard_per_issue_active.ratio,smsp__average_warps_issue_stalled_branch_resolving_per_issue_active.ratio,smsp__average_warps_issue_stalled_no_instruction_per_issue_active.ratio \
        --log-file "$OUT/$V/ncu_inst.csv" "$OUT/$V/md_gpu" < "$IN" > /dev/null 2>&1
done
[ -n "${GUARDA_EXE:-}" ] || rm -f "$OUT"/v*/md_gpu

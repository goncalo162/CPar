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

# v4 e v5 sem cudaEvents (tempo do ciclo) e com eles (v4t e v5t: tempo do kernel de forças),
# no mesmo job e com as corridas alternadas. Depois compara os ficheiros de saída da v4 e da
# v5 e mede o kernel com e sem o relógio fixo do ncu. O resto é do compara_v3.sh. Uso, do Mac:
#   scripts/upload_files.sh scripts/gpu/compara_v3.sh
#   JOB_SCRIPT=scripts/gpu/compara_v5.sh NRUNS=20 scripts/gpu/run_gpu.sh --u
VARIANTES="v4 v5 v4t v5t"
declare -A OPC=([v4]="PASSO_V4=1" [v5]="" [v4t]="PASSO_V4=1 TEMPOS_KERNEL=1" [v5t]="TEMPOS_KERNEL=1")
COM_METRICAS="v4 v5"; GUARDA_EXE=1
source scripts/gpu/compara_v3.sh

python3 -I - "$OUT" <<'PY' | tee "$OUT/saidas.txt"
import glob, sys
out = sys.argv[1]; NOMES = ("t", "T", "P", "KE", "PE", "E")
ler = lambda v, p: [open(f).read() for f in sorted(glob.glob(f"{out}/{v}/{p}_*.txt"))]
for p, n in (("m", "cp_average.txt"), ("x", "cp_traj.xyz")):
    a, b = ler("v4", p), ler("v5", p)
    print(f"{n}: {len(a)} + {len(b)} corridas, {len(set(a + b))} conteúdo(s) diferente(s)")
O = {v: [[l.split() for l in s.splitlines()[1:]] for s in ler(v, "o")] for v in ("v4", "v5")}
print("cp_output.txt: linhas", {len(r) for v in O for r in O[v]})
def dif(A, B, c): return max(abs(float(x[c]) - float(y[c])) for a in A for b in B for x, y in zip(a, b))
for c, n in enumerate(NOMES):
    print(f"  {n:2} v4-v4 {dif(O['v4'], O['v4'], c):.2e} | v5-v5 {dif(O['v5'], O['v5'], c):.2e} | v4-v5 {dif(O['v4'], O['v5'], c):.2e}"
          f" | igual em texto: {len({tuple(x[c] for x in r) for v in O for r in O[v]}) == 1}")
PY

# relógio: o mesmo kernel com o relógio fixo do ncu (base) e livre (none), e fora do ncu
for C in base none; do
    ncu --clock-control $C -k regex:forcas_ --launch-skip 20 --launch-count 5 --csv --page raw --print-units base \
        --metrics gpu__time_duration.sum,sm__cycles_elapsed.max,sm__cycles_elapsed.avg.per_second \
        --log-file "$OUT/relogio_$C.csv" "$OUT/v5t/md_gpu" < "$IN" > /dev/null 2>&1
done
# cudaEvents e nsys na mesma corrida; e o relógio que o nvidia-smi vê durante as corridas
nsys profile -t cuda -f true -o "$OUT/nsys_v5t" "$OUT/v5t/md_gpu" < "$IN" 2>&1 | grep '^tempo_' > "$OUT/nsys_v5t_eventos.txt"
nsys stats -r gpukernsum --format csv -o "$OUT/nsys_v5t" "$OUT/nsys_v5t.nsys-rep" > /dev/null 2>&1
nvidia-smi --query-gpu=clocks.sm,clocks.applications.graphics,clocks.default_applications.graphics,power.draw --format=csv -lms 20 > "$OUT/relogio_smi.csv" & SMI=$!
for _ in 1 2 3 4 5; do "$OUT/v5t/md_gpu" < "$IN" > /dev/null 2>&1; done; kill $SMI
rm -f "$OUT"/v*/md_gpu

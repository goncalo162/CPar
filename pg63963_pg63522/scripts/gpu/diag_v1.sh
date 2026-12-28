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

# Diagnósticos da v1 (forcas_paralelo_j). Uso, a partir do Mac:
#   JOB_SCRIPT=scripts/gpu/diag_v1.sh scripts/gpu/run_gpu.sh
#  1. K=16 vs K=32 sem fixar o relógio: ncu, nsys (duração de cada lançamento) e nvidia-smi
#  2. K=1 vs K=4: instruções, FLOPs, pipe FP64 e stalls (ncu), e o SASS
# Compila em gpu_<JOBID>/, por isso pode correr ao mesmo tempo que o job_gpu.sh.

set -uo pipefail
RAIZ="$PWD"; IN="$RAIZ/inputdata.txt"
OUT="$RAIZ/gpu_${SLURM_JOB_ID:-local}"
RONDAS=3; POR_RONDA=10
ml CUDA/11.8.0
mkdir -p "$OUT/src_gpu"; cp Makefile "$OUT/"; cp src_gpu/MD.cu "$OUT/src_gpu/"; cd "$OUT"
{ echo "nó: $(hostname)"; echo "CUDA_VISIBLE_DEVICES=${CUDA_VISIBLE_DEVICES:-}"; nvidia-smi -L
  nvidia-smi --query-gpu=clocks.max.sm,power.limit,clocks.applications.graphics --format=csv; md5sum src_gpu/MD.cu; } | tee info.txt

for K in 1 4 16 32; do
    make -B -s md_gpu SO_FORCAS=1 TEMPOS_KERNEL=1 K_POR_PART=$K && mv md_gpu md_k$K || exit 1
    cuobjdump -sass md_k$K > sass_k$K.txt
done

# ---- 1. relógio e potência ----
for K in 16 32; do
    ncu --clock-control none --launch-skip 20 --launch-count 1 --csv --page raw --print-units base \
        --metrics gpu__time_duration.sum,sm__cycles_elapsed.avg.per_second --log-file ncu_livre_k$K.csv ./md_k$K < "$IN" > /dev/null 2>&1
    nsys profile -f true -o nsys_k$K --trace=cuda --stats=false ./md_k$K < "$IN" > /dev/null 2>&1
    nsys stats -q -f csv -r gputrace -o nsys_k$K nsys_k$K.nsys-rep > /dev/null 2>&1
done
for r in $(seq $RONDAS); do for K in 16 32; do      # K alternado, para não confundir com a deriva do nó
    nvidia-smi -i "${CUDA_VISIBLE_DEVICES:-0}" --format=csv,noheader,nounits -lms 20 \
        --query-gpu=timestamp,clocks.sm,power.draw,clocks_throttle_reasons.active,utilization.gpu > smi_k${K}_$r.csv &
    SMI=$!
    for i in $(seq $POR_RONDA); do ./md_k$K < "$IN" 2>&1 > /dev/null | grep tempo_ >> tempos_k$K.txt; done
    kill $SMI; wait $SMI 2>/dev/null
done; done

# ---- 2. instruções por par ----
S=smsp__average_warps_issue_stalled
M=gpu__time_duration.sum,sm__pipe_fp64_cycles_active.avg.pct_of_peak_sustained_active,smsp__inst_executed.sum,smsp__thread_inst_executed.sum
M+=,sm__cycles_active.avg,sm__cycles_active.max,sm__inst_executed.avg.per_cycle_active,launch__registers_per_thread
for o in dadd dmul dfma; do M+=,sm__sass_thread_inst_executed_op_${o}_pred_on.sum; done
for s in long_scoreboard math_pipe_throttle wait short_scoreboard branch_resolving no_instruction not_selected; do M+=,${S}_${s}_per_issue_active.ratio; done
for K in 1 4 16; do
    ncu --launch-skip 20 --launch-count 1 --csv --page raw --print-units base --metrics "$M" \
        --log-file ncu_inst_k$K.csv ./md_k$K < "$IN" > /dev/null 2>&1
done
rm -f md_k*
echo fim | tee resumo.txt

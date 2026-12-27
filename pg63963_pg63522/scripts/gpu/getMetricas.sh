#!/bin/bash
# getMetricas.sh - métricas de GPU do md (corre NO CLUSTER, dentro de um job com GPU).
# Ver docs/ "Notas da A100 e métricas para a Fase 2" para o porquê de cada métrica.
#
# Uso:
#   bash scripts/gpu/getMetricas.sh EXE OUTDIR [opções]
#     --sem-nsys      não corre o nsys (P1: timeline)
#     --sem-ncu       não corre o ncu  (P2/P3: contadores)
#     --picos         corre também o micro-benchmark de picos (FP64 e PCIe), 1x por nó
#     --energia       amostra a potência da GPU durante NREP_ENERGIA corridas (P4)
#   KERNELS='regex'   só estes kernels no ncu (por defeito: todos)
#   SKIP=20 COUNT=5   lançamentos saltados / medidos no ncu (contam todos os kernels que
#                     passam no filtro KERNELS; com 5 kernels por passo, COUNT=5 ~ 1 de cada)
#
# Saída em OUTDIR/:
#   nsys_*.csv            resumos do nsys (kernels, memcpy, API)
#   ncu.ncu-rep           relatório completo (abre no Nsight Compute do Mac: roofline)
#   ncu_raw.csv           todas as métricas, 1 linha por lançamento medido
#   metricas.csv          resumo por kernel (o que vai para a tabela do relatório)
#   picos.txt             pico FP64 medido, PCIe H2D/D2H (com --picos)
#   energia.csv           potência ao longo do tempo (com --energia)
set -uo pipefail

EXE="${1:?uso: getMetricas.sh EXE OUTDIR [opções]}"; OUT="${2:?falta OUTDIR}"; shift 2
NSYS=1; NCU=1; PICOS=0; ENERGIA=0
for a in "$@"; do case "$a" in
    --sem-nsys) NSYS=0 ;; --sem-ncu) NCU=0 ;; --picos) PICOS=1 ;; --energia) ENERGIA=1 ;;
    *) echo "opção desconhecida: $a" >&2; exit 1 ;; esac; done

INPUT="${INPUT:-inputdata.txt}"
SKIP="${SKIP:-20}"; COUNT="${COUNT:-5}"; KERNELS="${KERNELS:-}"
NREP_ENERGIA="${NREP_ENERGIA:-50}"
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
mkdir -p "$OUT"
sec() { echo; echo "==================== $*"; }

# ---------------------------------------------------------------- P1: nsys
if (( NSYS )); then
    sec "nsys (timeline: kernels, memcpy, API)"
    if command -v nsys >/dev/null; then
        nsys profile -f true -o "$OUT/nsys" --trace=cuda --stats=false ./"$EXE" < "$INPUT" > /dev/null 2> "$OUT/nsys_log.txt"
        # o nsys 2022.4 (CUDA 11.8) usa nomes de relatórios sem "_"
        REPORTS=cuda_gpu_kern_sum,cuda_gpu_mem_time_sum,cuda_gpu_mem_size_sum,cuda_api_sum
        nsys stats --help-reports 2>&1 | grep -q cuda_gpu_kern_sum || REPORTS=gpukernsum,gpumemtimesum,gpumemsizesum,cudaapisum
        nsys stats -q -f csv -r "$REPORTS" \
             -o "$OUT/nsys" "$OUT/nsys.nsys-rep" >> "$OUT/nsys_log.txt" 2>&1
        for f in "$OUT"/nsys_*.csv; do echo "-- $(basename "$f")"; head -8 "$f" | cut -c1-160; done
    else
        echo "AVISO: nsys não encontrado (ml spider Nsight ?)"
    fi
fi

# ---------------------------------------------------------------- P2/P3: ncu
if (( NCU )); then
    sec "ncu (skip=$SKIP count=$COUNT kernels=${KERNELS:-todos})"
    METRICS=(
        gpu__time_duration.sum
        sm__throughput.avg.pct_of_peak_sustained_elapsed
        gpu__compute_memory_throughput.avg.pct_of_peak_sustained_elapsed
        sm__warps_active.avg.pct_of_peak_sustained_active
        sm__maximum_warps_per_active_cycle_pct
        launch__registers_per_thread
        launch__shared_mem_per_block_static
        launch__shared_mem_per_block_dynamic
        launch__block_size launch__grid_size
        launch__waves_per_multiprocessor
        sm__inst_executed.avg.per_cycle_active
        sm__sass_thread_inst_executed_op_dadd_pred_on.sum
        sm__sass_thread_inst_executed_op_dmul_pred_on.sum
        sm__sass_thread_inst_executed_op_dfma_pred_on.sum
        dram__bytes.sum
        lts__t_bytes.sum
        l1tex__t_bytes.sum
        sm__pipe_fp64_cycles_active.avg.pct_of_peak_sustained_active
        l1tex__t_sector_hit_rate.pct
        lts__t_sector_hit_rate.pct
        l1tex__data_bank_conflicts_pipe_lsu_mem_shared_op_ld.sum
        smsp__sass_average_branch_targets_threads_uniform.pct
        smsp__thread_inst_executed_per_inst_executed.ratio
        smsp__average_warps_issue_stalled_long_scoreboard_per_issue_active.ratio
        smsp__average_warps_issue_stalled_math_pipe_throttle_per_issue_active.ratio
        smsp__average_warps_issue_stalled_wait_per_issue_active.ratio
        smsp__average_warps_issue_stalled_barrier_per_issue_active.ratio
        smsp__average_warps_issue_stalled_short_scoreboard_per_issue_active.ratio
        smsp__average_warps_issue_stalled_not_selected_per_issue_active.ratio
    )
    KOPT=(); [ -n "$KERNELS" ] && KOPT=(-k "regex:$KERNELS")
    ncu -f -o "$OUT/ncu" "${KOPT[@]}" --launch-skip "$SKIP" --launch-count "$COUNT" \
        --section SpeedOfLight --section SpeedOfLight_HierarchicalDoubleRooflineChart \
        --section LaunchStats --section Occupancy --section WarpStateStats \
        --section ComputeWorkloadAnalysis --section MemoryWorkloadAnalysis \
        --metrics "$(IFS=,; echo "${METRICS[*]}")" \
        ./"$EXE" < "$INPUT" > "$OUT/ncu_log.txt" 2>&1
    if grep -q ERR_NVGPUCTRPERM "$OUT/ncu_log.txt"; then
        echo "AVISO: ERR_NVGPUCTRPERM -> contadores bloqueados neste cluster. Ficamos com nsys + tempos."
    elif [ -f "$OUT/ncu.ncu-rep" ]; then
        ncu -i "$OUT/ncu.ncu-rep" --csv --page raw --print-units base > "$OUT/ncu_raw.csv" 2>/dev/null
        python3 -I - "$OUT/ncu_raw.csv" "$OUT/metricas.csv" <<'PY'
import csv, sys, statistics as st
raw, out = sys.argv[1], sys.argv[2]
rows = list(csv.reader(open(raw)))
if len(rows) < 3: print("ncu_raw.csv vazio"); sys.exit()
hdr = rows[0]; data = rows[2:]            # linha 1 = unidades
col = {h: i for i, h in enumerate(hdr)}
def num(r, m):
    try: return float(r[col[m]].replace(",", ""))
    except (KeyError, ValueError): return float("nan")
kname = "Kernel Name" if "Kernel Name" in col else "Function Name"
por = {}
for r in data: por.setdefault(r[col[kname]][:60], []).append(r)
campos = ["kernel","lancamentos","tempo_us","gflops_fp64","ai_dram","ai_l2","compute_sol_pct","mem_sol_pct",
          "ocup_alc_pct","ocup_teo_pct","regs","shared_B","waves","ipc_sm","fp64_pipe_pct",
          "l1_hit_pct","l2_hit_pct","bank_conf","branch_unif_pct","threads_por_inst",
          "stall_long_sb","stall_math","stall_wait","stall_barrier","stall_short_sb","stall_not_sel"]
M = lambda rs, m: st.median([num(r, m) for r in rs])
with open(out, "w", newline="") as f:
    w = csv.writer(f); w.writerow(campos)
    for k, rs in por.items():
        t = M(rs, "gpu__time_duration.sum")                  # ns
        fl = M(rs, "sm__sass_thread_inst_executed_op_dadd_pred_on.sum") + \
             M(rs, "sm__sass_thread_inst_executed_op_dmul_pred_on.sum") + \
             2 * M(rs, "sm__sass_thread_inst_executed_op_dfma_pred_on.sum")
        dram, l2 = M(rs, "dram__bytes.sum"), M(rs, "lts__t_bytes.sum")
        w.writerow([k, len(rs), f"{t/1e3:.2f}", f"{fl/t:.1f}" if t else "nan",
            f"{fl/dram:.2f}" if dram else "inf", f"{fl/l2:.2f}" if l2 else "inf"] + [
            f"{M(rs, m):.3g}" for m in [
            "sm__throughput.avg.pct_of_peak_sustained_elapsed",
            "gpu__compute_memory_throughput.avg.pct_of_peak_sustained_elapsed",
            "sm__warps_active.avg.pct_of_peak_sustained_active",
            "sm__maximum_warps_per_active_cycle_pct",
            "launch__registers_per_thread"]] + [
            f"{M(rs,'launch__shared_mem_per_block_static')+M(rs,'launch__shared_mem_per_block_dynamic'):.0f}"] + [
            f"{M(rs, m):.3g}" for m in [
            "launch__waves_per_multiprocessor",
            "sm__inst_executed.avg.per_cycle_active",
            "sm__pipe_fp64_cycles_active.avg.pct_of_peak_sustained_active",
            "l1tex__t_sector_hit_rate.pct", "lts__t_sector_hit_rate.pct",
            "l1tex__data_bank_conflicts_pipe_lsu_mem_shared_op_ld.sum",
            "smsp__sass_average_branch_targets_threads_uniform.pct",
            "smsp__thread_inst_executed_per_inst_executed.ratio"] + [
            f"smsp__average_warps_issue_stalled_{s}_per_issue_active.ratio" for s in
            ["long_scoreboard","math_pipe_throttle","wait","barrier","short_scoreboard","not_selected"]]])
print(open(out).read())
PY
    else
        echo "AVISO: o ncu não gerou relatório; ver $OUT/ncu_log.txt"; tail -5 "$OUT/ncu_log.txt"
    fi
fi

# ---------------------------------------------------------------- P3: picos
if (( PICOS )); then
    sec "picos medidos (FP64 e PCIe)"
    cat > "$OUT/picos.cu" <<'CU'
#include <cstdio>
#include <cstdlib>
#include <cuda_runtime.h>
#define CK(x) do { cudaError_t e=(x); if(e!=cudaSuccess){fprintf(stderr,"%s:%d %s\n",__FILE__,__LINE__,cudaGetErrorString(e));exit(1);} } while(0)
/* 8 cadeias FMA independentes em double por thread (como o fma_kernel do gpu.sh do ACA) */
__global__ void fma64(double *out, long it, double b, double c) {
    double a0=threadIdx.x*1e-3,a1=a0+1,a2=a0+2,a3=a0+3,a4=a0+4,a5=a0+5,a6=a0+6,a7=a0+7;
    for (long i=0;i<it;i++){a0=fma(a0,b,c);a1=fma(a1,b,c);a2=fma(a2,b,c);a3=fma(a3,b,c);
                            a4=fma(a4,b,c);a5=fma(a5,b,c);a6=fma(a6,b,c);a7=fma(a7,b,c);}
    out[blockIdx.x*blockDim.x+threadIdx.x]=a0+a1+a2+a3+a4+a5+a6+a7;
}
__global__ void vazio() {}
int main() {
    cudaDeviceProp p; CK(cudaGetDeviceProperties(&p,0));
    cudaEvent_t e0,e1; CK(cudaEventCreate(&e0)); CK(cudaEventCreate(&e1)); float ms;
    { int th=256, bl=p.multiProcessorCount*8; long it=1<<18; double *o;
      CK(cudaMalloc(&o,(size_t)bl*th*8)); fma64<<<bl,th>>>(o,1000,0.9999999,1e-7);
      CK(cudaEventRecord(e0)); fma64<<<bl,th>>>(o,it,0.9999999,1e-7); CK(cudaEventRecord(e1));
      CK(cudaEventSynchronize(e1)); CK(cudaGetLastError()); CK(cudaEventElapsedTime(&ms,e0,e1));
      printf("pico FP64 medido        : %.1f GFLOP/s\n", 2.0*8*it*(double)bl*th/(ms*1e-3)*1e-9); CK(cudaFree(o)); }
    { const int R=1000; vazio<<<1,1>>>(); CK(cudaDeviceSynchronize());
      CK(cudaEventRecord(e0)); for(int i=0;i<R;i++) vazio<<<1,1>>>(); CK(cudaEventRecord(e1));
      CK(cudaEventSynchronize(e1)); CK(cudaEventElapsedTime(&ms,e0,e1));
      printf("lançamento de kernel    : %.2f us (média de %d, kernel vazio)\n", ms*1e3/R, R); }
    size_t sizes[] = {24, 3*5000*8, 64<<20};              /* 3 escalares, posições N=5000, 64 MiB */
    const char *nome[] = {"24 B (3 escalares)", "117 KiB (posições)", "64 MiB"};
    for (int pin=0; pin<2; pin++) for (int s=0; s<3; s++) {
        size_t n=sizes[s]; void *h, *d; CK(cudaMalloc(&d,n));
        if (pin) CK(cudaMallocHost(&h,n)); else h=malloc(n);
        int R = n > (1<<20) ? 20 : 200;
        for (int dir=0; dir<2; dir++) {
            cudaMemcpyKind k = dir ? cudaMemcpyDeviceToHost : cudaMemcpyHostToDevice;
            CK(dir ? cudaMemcpy(h,d,n,k) : cudaMemcpy(d,h,n,k));
            CK(cudaEventRecord(e0));
            for (int i=0;i<R;i++) CK(dir ? cudaMemcpy(h,d,n,k) : cudaMemcpy(d,h,n,k));
            CK(cudaEventRecord(e1)); CK(cudaEventSynchronize(e1)); CK(cudaEventElapsedTime(&ms,e0,e1));
            double us=ms*1e3/R;
            printf("%s %-20s %s: %9.2f us  %8.2f GB/s\n", pin?"pinned  ":"pageable", nome[s],
                   dir?"D2H":"H2D", us, n/(us*1e-6)*1e-9);
        }
        if (pin) CK(cudaFreeHost(h)); else free(h); CK(cudaFree(d));
    }
    return 0;
}
CU
    nvcc -O3 -arch=sm_80 "$OUT/picos.cu" -o "$OUT/picos" && "$OUT/picos" | tee "$OUT/picos.txt"
    rm -f "$OUT/picos"
fi

# ---------------------------------------------------------------- P4: energia
if (( ENERGIA )); then
    sec "energia ($NREP_ENERGIA corridas seguidas, amostragem a 50 ms)"
    nvidia-smi --query-gpu=timestamp,power.draw --format=csv,noheader,nounits -lms 50 > "$OUT/energia.csv" &
    SMI=$!; sleep 2                                   # 2 s de GPU parada como linha de base
    t0=$(date +%s.%N)
    for i in $(seq 1 "$NREP_ENERGIA"); do ./"$EXE" < "$INPUT" > /dev/null 2>&1; done
    t1=$(date +%s.%N); sleep 2; kill $SMI 2>/dev/null
    awk -F', ' -v t="$(awk -v a="$t0" -v b="$t1" 'BEGIN{print b-a}')" -v n="$NREP_ENERGIA" \
        '{p[NR]=$2; s+=$2} END {printf "potência média: %.1f W  | tempo: %.2f s  | energia por corrida ~ %.2f J (inclui o arranque de cada processo)\n", s/NR, t, s/NR*t/n}' \
        "$OUT/energia.csv" | tee "$OUT/energia_resumo.txt"
fi
echo; echo "== métricas em $OUT/"

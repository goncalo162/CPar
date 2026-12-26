#!/bin/bash
# Mede um ponto do roofline do MD no Deucalion (A64FX) e, opcionalmente, o telhado de memória.
#
# Uso (no Mac, na pasta do projeto, como o recolhe.sh):
#   ./roofline.sh stream                 # 1x: mede a largura de banda (triad) e calibra os contadores de memória
#   ./roofline.sh md "Arvore+Pipelining" # mede a versão do MD que está NO CLUSTER (src/ + Makefile)
#   ./upload_base.sh && ./roofline.sh base  # mede a versão inicial (pasta base/), 1 thread, label "Base"
#
# Para cada versão: envia-a primeiro (scripts/upload_files.sh src/MD.cpp src/forces.c Makefile)
# e corre "./roofline.sh md <nome>". Cada ponto é acrescentado a resultados/roofline.csv.
# Depois: python3 roofline_plot.py resultados/roofline.csv resultados/stream.txt
#
# Contadores (A64FX, ver notas no fim):
#   FLOPs        = fp_dp_fixed_ops_spec + 4 * fp_dp_scale_ops_spec   (SVE 512 b = 4 blocos de 128 b)
#   bytes HBM    = 256 * (bus_read_total_mem + bus_write_total_mem)  (1 contagem = 1 linha de 256 B;
#                  contadores por CMG -> mede-se em modo sistema num core de cada CMG: 0,12,24,36)
#   bytes L2->L1 = 256 * l1d_cache_refill
#   bytes HBM->L2 (alternativa por core) = 256 * l2d_cache_refill

MODE="${1:-}"
LABEL="${2:-sem_nome}"
NRUNS="${NRUNS:-5}"
THREADS="${THREADS:-48}"

REMOTE=deucalion
DIR=/projects/F202500010HPCVLABUMINHO/2026-2027cp/mei.2026.pg63522
ACCOUNT=f202500010hpcvlabuminhoa

mkdir -p resultados

case "$MODE" in
  stream)
    OUT=resultados/stream.txt
    ssh "$REMOTE" "cd $DIR && THREADS='$THREADS' srun -A $ACCOUNT -p normal-arm -t 15 -N1 -n1 -c 48 --exclusive bash -s" <<'REMOTO' | tee "$OUT"
ml GCC >/dev/null 2>&1
mkdir -p roofline_tmp && cd roofline_tmp
cat > triad.c <<'EOF'
#include <stdio.h>
#include <stdlib.h>
#include <omp.h>
#define N (1L << 26)          /* 64 M doubles por array = 512 MiB; 3 arrays = 1,5 GiB >> L2 (32 MiB) */
#define REPS 20
int main(void) {
    double *a = malloc(N * sizeof(double)), *b = malloc(N * sizeof(double)), *c = malloc(N * sizeof(double));
#ifdef SEM_NUMA
    /* inicialização em série: todas as páginas ficam na HBM do CMG 0 ("w/out NUMA" dos slides) */
    for (long i = 0; i < N; i++) { a[i] = 0.0; b[i] = 1.0; c[i] = 2.0; }
#else
    /* first touch paralelo: cada página fica na HBM do CMG da thread que a usa */
    #pragma omp parallel for schedule(static)
    for (long i = 0; i < N; i++) { a[i] = 0.0; b[i] = 1.0; c[i] = 2.0; }
#endif
    double best = 1e30, s = 3.0;
    for (int r = 0; r < REPS; r++) {
        double t0 = omp_get_wtime();
        #pragma omp parallel for schedule(static)
        for (long i = 0; i < N; i++) a[i] = b[i] + s * c[i];
        double t = omp_get_wtime() - t0;
        if (r > 0 && t < best) best = t;   /* ignora a 1.a repetição */
    }
    printf("TRIAD_N %ld\nTRIAD_REPS %d\n", N, REPS);
    printf("TRIAD_BEST_S %.6f\n", best);
    printf("TRIAD_GBS_24B %.1f\n", 24.0 * N / best / 1e9);   /* convenção do STREAM: 2 loads + 1 store */
    printf("CHECK %f\n", a[N / 2]);
    return 0;
}
EOF
gcc -O3 -fopenmp -mcpu=a64fx -msve-vector-bits=512 triad.c -o triad || exit 1
gcc -O3 -fopenmp -mcpu=a64fx -msve-vector-bits=512 -DSEM_NUMA triad.c -o triad_sem_numa || exit 1
export OMP_NUM_THREADS=$THREADS OMP_PROC_BIND=close OMP_PLACES=cores
echo "nó: $(hostname)   threads: $THREADS"
lscpu | grep -iE 'model name|MHz|^CPU\(s\)|NUMA node[0-9]'
# contadores de memória em modo sistema, 1 core por CMG, durante a corrida toda
perf stat -a -C 0,12,24,36 -x, -e bus_read_total_mem,bus_write_total_mem -o bus.tmp &
BP=$!; sleep 0.5
./triad
kill -INT $BP; wait $BP 2>/dev/null
echo "--- contadores de memória (soma dos 4 CMG):"
grep -E 'bus_' bus.tmp
R=$(awk -F, '/bus_read_total_mem/{print $1}' bus.tmp)
W=$(awk -F, '/bus_write_total_mem/{print $1}' bus.tmp)
# triad: 20 repetições + inicialização (3 stores). Bytes esperados ~ (20*3 + 3)*N*8 (sem contar write-allocate)
awk -v r="$R" -v w="$W" 'BEGIN{
  n = 2^26; esp = (20*3 + 3) * n * 8;
  printf "BUS_READ %s\nBUS_WRITE %s\n", r, w;
  printf "Bytes esperados (sem write-allocate): %.3g\n", esp;
  printf "Bytes medidos se 1 contagem = 256 B:  %.3g  (razão %.2f)\n", (r+w)*256, (r+w)*256/esp;
  print "Razão ~1 (ou ~1,3 com write-allocate do array a) confirma 256 B por contagem.";
}'
echo "--- teto 'w/out NUMA' (dados todos na HBM do CMG 0):"
./triad_sem_numa | sed 's/^TRIAD_/SEMNUMA_/'
cd .. && rm -rf roofline_tmp
REMOTO
    echo "== guardado em $OUT"
    ;;

  md|base)
    CSV=resultados/roofline.csv
    [ -f "$CSV" ] || echo "label,threads,tempo_s,fixed,scale,l1d_refill,l2d_refill,bus_read,bus_write" > "$CSV"
    WDIR="$DIR"
    TLIM=15
    if [ "$MODE" = base ]; then
      # ~325 s por execução (x2 por run: perf + tempo) -> só 1 run e limite de 30 min
      NRUNS=1
      TLIM=30
      # versão inicial (sequencial, sem OpenMP), enviada antes com ./upload_base.sh para roofline_base/
      WDIR="$DIR/roofline_base"
      THREADS=1
      [ "$LABEL" = sem_nome ] && LABEL=Base
    fi
    LINE=$(ssh "$REMOTE" "cd $WDIR && THREADS='$THREADS' NRUNS='$NRUNS' srun -A $ACCOUNT -p normal-arm -t $TLIM -N1 -n1 -c 48 --exclusive bash -s" <<'REMOTO'
ml GCC >/dev/null 2>&1
make -s clean >/dev/null 2>&1; make -s md >&2 || exit 1
export OMP_NUM_THREADS=$THREADS OMP_PROC_BIND=close OMP_PLACES=cores
EV=task-clock,fp_dp_fixed_ops_spec,fp_dp_scale_ops_spec,l1d_cache_refill,l2d_cache_refill
rm -f linhas.tmp
for r in $(seq 1 $NRUNS); do
  perf stat -a -C 0,12,24,36 -x, -e bus_read_total_mem,bus_write_total_mem -o bus.tmp &
  BP=$!; sleep 0.5
  perf stat -x, -e "$EV" -o st.tmp ./md < inputdata.txt > /dev/null
  kill -INT $BP; wait $BP 2>/dev/null
  # tempo de parede: medido à parte com date (perf -x, não imprime o elapsed)
  t0=$(date +%s.%N); ./md < inputdata.txt > /dev/null; t1=$(date +%s.%N)
  g() { awk -F, -v e="$1" '$3==e {print $1}' "$2"; }
  echo "$(awk -v a="$t0" -v b="$t1" 'BEGIN{printf "%.4f", b-a}'),$(g fp_dp_fixed_ops_spec st.tmp),$(g fp_dp_scale_ops_spec st.tmp),$(g l1d_cache_refill st.tmp),$(g l2d_cache_refill st.tmp),$(g bus_read_total_mem bus.tmp),$(g bus_write_total_mem bus.tmp)" >> linhas.tmp
  echo "run $r: $(tail -1 linhas.tmp)" >&2
done
# fica com a run de tempo mediano
sort -t, -k1 -g linhas.tmp | sed -n "$(( (NRUNS + 1) / 2 ))p"
rm -f linhas.tmp st.tmp bus.tmp
REMOTO
)
    [ -z "$LINE" ] && { echo "falhou"; exit 1; }
    echo "$LABEL,$THREADS,$LINE" >> "$CSV"
    echo "== acrescentado a $CSV:"; echo "$LABEL,$THREADS,$LINE"
    ;;

  *) echo "uso: ./roofline.sh stream | ./roofline.sh md <nome_da_versao> | ./roofline.sh base [nome]"; exit 1 ;;
esac

# Notas sobre os contadores (A64FX PMU Events, Fujitsu):
# - fp_dp_scale_ops_spec conta operações SVE como se o vetor tivesse 128 bits (2 doubles; FMA conta 2x).
#   Com -msve-vector-bits=512 cada instrução vale 4x isso. Verificação: no MD, 4*scale/(N^2 * passos)
#   dá ~30-35 FLOP por par, o que bate com as contas à mão do ciclo j.
# - bus_*_total_mem contam transações de 256 B entre o CMG medido e a sua HBM. São contadores
#   "uncore" por CMG: só contam em modo sistema (-a) e é preciso 1 core em cada CMG. Se o perf
#   recusar (perf_event_paranoid), usa a alternativa por core: 256 * l2d_cache_refill.

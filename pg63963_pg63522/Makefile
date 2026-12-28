CC = gcc
SRC = src/
CFLAGS  = -O3 -ffast-math -fopenmp -mcpu=a64fx -msve-vector-bits=512
REPCFLAGS = $(CFLAGS) -g
# flags extra só para os kernels O(N^2) (src/newton.c): divisão aproximada
# (frecpe + Newton); a precisão total é recuperada no código (ver newton.c)
KERNEL_FLAGS = -mlow-precision-div
LDFLAGS = -Wl,--build-id=sha1

BUS_PUS ?= 0,12,24,36

PERF_EVENTS = task-clock,cycles,instructions,br_pred,br_mis_pred,L1-dcache-loads,L1-dcache-load-misses,l2d_cache_refill,fp_dp_fixed_ops_spec,fp_dp_scale_ops_spec,fp_sp_fixed_ops_spec,fp_sp_scale_ops_spec,fp_hp_fixed_ops_spec,fp_hp_scale_ops_spec

BUS_EVENTS = bus_read_total_mem,bus_write_total_mem

# ---- GPU (Fase 2) ----
NVCC = nvcc
NVFLAGS = -O3 -arch=sm_80
# nº de partículas (make -B md_gpu NPART=... para mudar) e variante a compilar
NPART ?= 5000
# threads por partícula no forcas_paralelo_j (divide 32); K_POR_PART=1 compila o kernel da v0
# 16 é o mais rápido na varredura (scripts/gpu/varre_k.sh, job 2380831)
K_POR_PART ?= 16
KERNEL_DEFS = $(if $(filter 1,$(K_POR_PART)),-DKERNEL_V0,-DK_POR_PART=$(K_POR_PART))
# SO_FORCAS=1 compila a v1: só as forças na GPU, com cópias em todos os passos
# DIV_IEEE=1 compila a v2: divisão 1.0/r2 completa e s = 2*i2*i4 - 1
# S_I4=1 compila só a primeira parte da v3: divisão curta, mas ainda com s = 2*i2*i4 - 1
SO_FORCAS ?=
DIV_IEEE ?=
S_I4 ?=
# TILE=0 compila a v3; TILE=128 ou 256: forcas_tiles (v4 e v5). As opções das versões antigas desligam-no
TILE ?= 128
TILE_DEF = -DTILE=$(if $(SO_FORCAS)$(DIV_IEEE)$(S_I4)$(filter 1,$(K_POR_PART)),0,$(TILE))
# PASSO_V4=1 compila a v4: passo com 3 kernels, sem sobrepor as forças ao fprintf
# TEMPOS_KERNEL=1 mede o kernel de forças com cudaEvents (tempo_kernel_forcas_s); atrasa o ciclo
PASSO_V4 ?=
TEMPOS_KERNEL ?=
GPU_DEFS = -DNPART=$(NPART) $(if $(SO_FORCAS),-DOFFLOAD_SO_FORCAS) $(if $(SO_FORCAS)$(DIV_IEEE),-DDIV_IEEE) $(if $(SO_FORCAS)$(DIV_IEEE)$(S_I4),-DS_I4) $(TILE_DEF) $(if $(PASSO_V4),-DPASSO_V4) $(if $(TEMPOS_KERNEL),-DTEMPOS_KERNEL) $(KERNEL_DEFS)

.DEFAULT_GOAL = all
.PHONY: all clean cleanBenchmarks run runTest runRecord svecheck runSVECheck

OBJS = MD.o newton.o

md: $(SRC)MD.cpp $(SRC)newton.c $(SRC)md.h
	$(CC) $(CFLAGS) -x c -c $(SRC)MD.cpp -o MD.o
	$(CC) $(CFLAGS) $(KERNEL_FLAGS) -c $(SRC)newton.c -o newton.o
	$(CC) $(CFLAGS) $(OBJS) -lm $(LDFLAGS) -o md

# O md só compila nos nós ARM (A64FX) e o md_gpu nos x86 com nvcc (ml CUDA/11.8.0):
# o make gera o que a máquina atual suporta e avisa do que ficou por gerar.
ifeq ($(shell uname -m),aarch64)
all: md
	@echo "AVISO: md_gpu não gerado (precisa de um nó x86 com 'ml CUDA/11.8.0')"
else
all: md_gpu
	@echo "AVISO: md não gerado (precisa de um nó ARM A64FX)"
endif

md_gpu: src_gpu/MD.cu
	$(NVCC) $(NVFLAGS) $(GPU_DEFS) src_gpu/MD.cu -o md_gpu

# Submete a partir do login node; é o job que compila o md_gpu, no nó GPU
run:
	sbatch scripts/gpu/job_gpu.sh

# Auto-teste dos kernels SVE contra a versão escalar (diagnóstico de NaN)
svecheck: $(SRC)MD.cpp
	$(CC) $(CFLAGS) -DMD_SVE_CHECK $(SRC)MD.cpp -lm $(LDFLAGS) -o md_check

clean:
	rm -f ./md ./md_gpu $(OBJS) \
	    cp_average.txt \
	    0_average.txt \
	    cp_output.txt \
	    0_output.txt \
	    a_average.txt \
	    a_output.txt \
	    cp_traj.xyz \
	    0_traj.xyz \
	    a_traj.xyz \
	    bus_counters.txt

cleanBenchmarks: clean
	rm -rf benchmark_* \
		   single_* \
	       report_* \
	       out.* \
	       err.*

export OMP_NUM_THREADS ?= 48
export OMP_PROC_BIND ?= close
export OMP_PLACES ?= cores
export OMP_WAIT_POLICY ?= active

runTest:
	@perf stat -e $(PERF_EVENTS) ./md < inputdata.txt

runTestMem:
	@perf stat -a -C $(BUS_PUS) -e $(BUS_EVENTS) ./md < inputdata.tx

runSVECheck: svecheck
	./md_check < inputdata.txt

runRecord: $(SRC)MD.cpp $(SRC)newton.c $(SRC)md.h
	$(CC) $(REPCFLAGS) -x c -c $(SRC)MD.cpp -o MD.o
	$(CC) $(REPCFLAGS) $(KERNEL_FLAGS) -c $(SRC)newton.c -o newton.o
	$(CC) $(REPCFLAGS) $(OBJS) -lm $(LDFLAGS) -o md
	perf record -F 1000 -g ./md < inputdata.txt
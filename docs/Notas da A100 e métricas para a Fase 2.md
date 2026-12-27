# Notas da A100 e métricas para a Fase 2

27 de dez. de 2026 · @Miguel

Todos os números para avaliar antes de escrever o getMetricas.sh. Os marcados como estimativa são contas no papel, a confirmar com as primeiras medições.

## Valores da A100 do Deucalion

O nó é o gnx516, com A100-SXM4-40GB e 2 CPUs AMD EPYC 7742 (o job via 1 GPU, com --gpus=1; quantas há por nó, confirma com \`sinfo -o "%N %G"\`). O limite de potência da GPU é de 400 W. Os valores marcados como “medido” vêm da corrida `gpu-2297055` do `gpu.sh` do repo ACA\_TP, de 5 de dezembro. Os outros são teóricos.

| Grandeza | Valor | Origem |
| --- | --- | --- |
| SMs | 108 | medido |
| Relógio máximo dos SMs | 1410 MHz | medido |
| Pico FP64 (sem tensor cores) | 108 × 32 FMA × 2 × 1,41 GHz ≈ **9,7 TFLOP/s** | teórico, falta medir |
| Pico FP32 | 16,8 TFLOP/s | medido (FMA em float) |
| Memória global (HBM2) | 39,5 GiB | medido |
| Largura de banda da HBM | 1555 GB/s teóricos, **1280 GB/s** medidos com o Triad (82%) | medido |
| L2 | 40 MiB (2 partições de 20 MiB) | medido |
| L1 + shared por SM | 192 KiB, dos quais até 164 KiB são shared | medido (164) / whitepaper (192) |
| Shared por bloco | **48 KiB** por omissão, mais só com `cudaFuncSetAttribute` | medido |
| Registos por SM | 65 536 (32 bits) | medido |
| Threads residentes por SM | 2048 (64 warps) | medido |
| Threads residentes na GPU | 108 × 2048 = 221 184 | derivado |
| Warp | 32 threads | medido |
| Driver / CUDA | 580.178, até CUDA 13.0; módulo `CUDA/11.8.0` | medido |
| Ligação ao CPU | PCIe Gen4 x16, \~25 GB/s efetivos | teórico, a medir |

**Ridge point do roofline (DRAM):** 9,7 TFLOP/s ÷ 1,28 TB/s ≈ **7,6 FLOP/byte**. Um kernel com intensidade aritmética acima disto é limitado pelo cálculo.

## Valores do MD com N = 5000

São 201 passos, sem cutoff, com todos contra todos. Os FLOPs por par são uma contagem à mão da versão com potências em árvore, e o `ncu` vai dar o número real.

| Grandeza | Valor | Conta |
| --- | --- | --- |
| Posições (rx, ry, rz) | 117 KiB | 3 × 5000 × 8 B |
| Todos os dados (r, v, a) | 352 KiB | 9 × 5000 × 8 B |
| Ocupação da L2 | 0,29% (posições), 0,86% (tudo) | ÷ 40 MiB |
| Ocupação da L1 de 1 SM | 61% (posições), 183% (tudo, não cabe) | ÷ 192 KiB |
| Tile de 256 partículas | 6 KiB, ou seja 12,5% dos 48 KiB de shared por bloco | 256 × 3 × 8 B |
| Pares por passo, N² (sem 3.ª lei) | 24 995 000 | N(N−1) |
| Pares por passo, com 3.ª lei | 12 497 500 | N(N−1)/2 |
| FLOPs por par (estimativa) | \~23 | 3 sub + r² (5) + 1/r² (1) + potências e força (6) + energia (2) + 3 FMA nas acumulações (6) |
| FLOPs por passo (N²) | \~575 MFLOP | 25 M × 23 |
| FLOPs no total (201 passos) | \~116 GFLOP |  |
| Threads com 1 por partícula | 5000, ou seja **2,3%** das 221 184 |  |
| Blocos de 256 com 1 thread por partícula | 20 para 108 SMs, com **88 SMs parados** | ceil(5000/256) |
| Threads com 1 warp por partícula | 160 000, ou seja 72% | 5000 × 32 |
| Registos por thread para 100% de ocupação | ≤ 32 | 65 536 ÷ 2048 |
| Transferência por passo no port ingénuo | 117 KiB H2D + 117 KiB D2H + PE |  |

**Atenção à divisão:** na A100, a divisão em FP64 não é uma instrução única. O compilador gera uma sequência (estimativa inicial do inverso mais iterações de Newton) com várias instruções FP64. Por isso, “1 FLOP” no papel custa bastante mais na prática. É o mesmo problema do `fdiv` no A64FX, e vale uma subsecção.

## Estimativas de tempo e onde vai doer

A minha previsão para a versão final é de **25 a 50 ms** para os 201 passos, 3,5 a 7 vezes menos do que os 172,8 ms do OpenMP no A64FX. Com kernels tão curtos, os custos fixos por passo passam a pesar tanto como o cálculo. Todos os valores são estimativas de ordem de grandeza.

| Efeito | Estimativa | Peso face a \~30 ms | Passo que o ataca |
| --- | --- | --- | --- |
| Limite inferior do cálculo (pico FP64) | 116 GFLOP ÷ 9,7 TFLOP/s ≈ 12 ms (60 µs por passo) | — | — |
| Cálculo realista (30 a 50% do pico, com a divisão expandida) | 25 a 40 ms | a maior parte | 4, 5, 6 |
| Lançamentos de kernels | \~3 a 5 µs cada × 4 a 6 por passo × 201 ≈ 3 a 6 ms | 10 a 20% | 7 (fusão, CUDA Graphs) |
| Escalares de volta em cada passo (para o fprintf) | 1 cópia sincronizada de \~10 a 20 µs × 201 ≈ 2 a 4 ms | 7 a 13% | 3 (juntar tudo numa só cópia) |
| Cópias de N valores no port ingénuo | 2 × 117 KiB por passo, \~30 µs com a latência, × 201 ≈ 6 ms | 20% (só no passo 1) | 2 |
| Arranque do contexto CUDA | 100 a 500 ms, uma vez | **maior do que a simulação** | reportar à parte |
| Ocupação com 1 thread por i | 2,3% das threads, 88 SMs parados | pode multiplicar o tempo do kernel por \~5 | 4 |
| Atómicos da 3.ª lei de Newton | 12,5 M `atomicAdd` FP64 por componente e por passo, com contenção | provavelmente pior do que fazer N² | 8 (testar e explicar) |

**Consequências para o relatório:**

- O arranque do contexto CUDA tem de ser medido e apresentado à parte. Se não for, o tempo total do `make run` diz pouco sobre a qualidade dos kernels.
- Com N = 5000, a GPU está sub-aproveitada por natureza. O teste com vários N (até 50 000) é o que mostra onde a GPU ganha a sério, porque o trabalho cresce com N² e os custos fixos não.
- A tabela acima é a hipótese. A tabela da Fase 2 do relatório confirma-a ou desmente-a, passo a passo.

## Métricas por prioridade

A prioridade diz quando medir cada uma. **P1** mede-se em todas as corridas, e é barato (cudaEvent e nsys). **P2** mede-se em cada versão da tabela principal, com o `ncu` só em 1 ou 2 lançamentos de cada kernel, porque o ncu repete cada kernel várias vezes. **P3** mede-se só no passo em que conta. **P4** é extra, se houver tempo. Os nomes das métricas são do Nsight Compute 2022+. Confirma-os com `ncu --query-metrics`, porque mudam um pouco entre versões.

| Prioridade | Métrica | Onde / nome | Para que serve |
| --- | --- | --- | --- |
| P1 sempre | Tempo do ciclo dos 201 passos | cudaEvent à volta do ciclo | O resultado principal |
| P1 sempre | Arranque do contexto CUDA | `cudaFree(0)` cronometrado antes do ciclo | Separar o custo fixo do trabalho |
| P1 sempre | Tempo total do processo | `date` no job (já no job\_gpu.sh) | É o que o `make run` mede |
| P1 sempre | % do tempo em kernels, memcpy e API | nsys: `cuda_gpu_kern_sum`, `cuda_gpu_mem_time_sum`, `cuda_api_sum` | Decidir onde vivem os dados (passos 1, 2, 7) |
| P1 sempre | Nº de lançamentos e de cópias por passo | nsys (contagens dos relatórios acima ÷ 201) | Custos fixos por passo |
| P1 sempre | Validação | comparação com a referência da Fase 1 | Sem ela, nenhum número conta |
| P2 cada versão | Duração de cada kernel | `gpu__time_duration.sum` | Qual kernel pesa |
| P2 cada versão | Compute SOL | `sm__throughput.avg.pct_of_peak_sustained_elapsed` | Quão perto do pico de cálculo |
| P2 cada versão | Memory SOL | `gpu__compute_memory_throughput.avg.pct_of_peak_sustained_elapsed` | Quão perto do pico de memória |
| P2 cada versão | Ocupação alcançada e teórica | `sm__warps_active.avg.pct_of_peak_sustained_active`, `sm__maximum_warps_per_active_cycle_pct` | Passo 4, a decisão principal |
| P2 cada versão | Registos, shared e waves | `launch__registers_per_thread`, `launch__shared_mem_per_block_static`, `launch__waves_per_multiprocessor` | Porque é que a ocupação teórica é a que é |
| P2 cada versão | IPC por SM | `sm__inst_executed.avg.per_cycle_active` | O equivalente ao IPC da Fase 1 |
| P2 cada versão | FLOPs FP64 | `sm__sass_thread_inst_executed_op_dadd_pred_on.sum`, `..._dmul_...`, `..._dfma_...` → add + mul + 2·fma | GFLOP/s e roofline |
| P2 cada versão | Bytes da DRAM e da L2 | `dram__bytes.sum`, `lts__t_bytes.sum` | Intensidade aritmética e roofline hierárquico |
| P2 cada versão | Utilização do pipe FP64 | `sm__pipe_fp64_cycles_active.avg.pct_of_peak_sustained_active` | Confirmar que é compute-bound |
| P2 cada versão | Razões de stall dos warps | secção `WarpStateStats` (long scoreboard, math pipe throttle, wait, barrier) | Explicar porque está lento, como as cadeias RAW na Fase 1 |
| P3 passo específico | Hit rate da L1 e da L2 | `l1tex__t_sector_hit_rate.pct`, `lts__t_sector_hit_rate.pct` | Passo 5 (tiling) |
| P3 passo específico | Conflitos de banco na shared | `l1tex__data_bank_conflicts_pipe_lsu_mem_shared_op_ld.sum` | Passo 5 (layout do tile) |
| P3 passo específico | Divergência | `smsp__sass_average_branch_targets_threads_uniform.pct`, `smsp__thread_inst_executed_per_inst_executed.ratio` | Passo 6 (j == i, último tile) |
| P3 passo específico | Atómicos | secção `MemoryWorkloadAnalysis` (operações atómicas na L2) | Passo 8 (3.ª lei) |
| P3 passo específico | Pico FP64 medido | micro-benchmark FMA em double (copiado do gpu.sh) | Teto real do roofline |
| P3 passo específico | Largura de banda PCIe medida | `cudaMemcpy` de 117 KiB cronometrado, 100 vezes | Justificar o passo 2 com números |
| P4 extra | Energia por corrida | `nvidia-smi --query-gpu=power.draw` em amostragem, ou NVML | Comparar a energia do A64FX com a da A100 |
| P4 extra | Escalabilidade com várias GPUs | tempo por nº de GPUs (1, 2, 4) | Passo 9 |

**Risco a testar logo na primeira submissão:** se o `ncu` der `ERR_NVGPUCTRPERM`, os contadores estão bloqueados no Deucalion e as métricas P2 e P3 ficam fora. Nesse caso sobram o nsys, os tempos e as contas desta página.

## Como recolher

A separação é a mesma da Fase 1. Os tempos saem de corridas limpas, e os contadores de corridas à parte, porque o `ncu` torna o programa dezenas de vezes mais lento.

**1. Tempos (P1):** já estão no `job_gpu.sh`, com aquecimento, 10 corridas e mediana. O cudaEvent do ciclo e o arranque do contexto saem do próprio `md_gpu`, que os imprime no fim.

**2. Timeline (P1), uma corrida:**

```bash
nsys profile -o $OUT/nsys --stats=false ./md_gpu < inputdata.txt
nsys stats -r cuda_gpu_kern_sum,cuda_gpu_mem_time_sum,cuda_api_sum \
           -f csv -o $OUT/nsys $OUT/nsys.nsys-rep
```

**3. Contadores (P2 e P3), só alguns lançamentos de cada kernel:** salta os primeiros passos, que aquecem as caches, e mede um lançamento por kernel.

```bash
ncu --launch-skip 20 --launch-count 5 \
    --section SpeedOfLight --section LaunchStats --section Occupancy \
    --section ComputeWorkloadAnalysis --section MemoryWorkloadAnalysis \
    --section WarpStateStats \
    --metrics sm__sass_thread_inst_executed_op_dadd_pred_on.sum,sm__sass_thread_inst_executed_op_dmul_pred_on.sum,sm__sass_thread_inst_executed_op_dfma_pred_on.sum,dram__bytes.sum,lts__t_bytes.sum,sm__pipe_fp64_cycles_active.avg.pct_of_peak_sustained_active \
    --csv --page raw -o $OUT/ncu ./md_gpu < inputdata.txt
```

O `-o` guarda também um `.ncu-rep` que abres no Nsight Compute do Mac, com o roofline já desenhado. Dá jeito para as figuras.

**4. Picos medidos (P3), uma vez por nó:** um micro-benchmark com o FMA em double e com `cudaMemcpy` de 117 KiB, baseado no `gpu.sh` do ACA. Dá o teto FP64 real e a largura de banda e a latência reais do PCIe.

**5. Energia (P4):** `nvidia-smi --query-gpu=power.draw --format=csv -lms 50` em fundo durante a corrida. A energia é o integral da potência no tempo. Com corridas de \~30 ms é preciso repetir a simulação em ciclo para ter amostras suficientes, ou usar um N maior.

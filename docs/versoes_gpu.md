# Versões do MD em GPU (Fase 2)

Referência de todas as versões: a versão final da Fase 1 (OpenMP, struct `fp[t]`), **0,1728 s** a 48 threads no A64FX.

Valores medidos do nó (A100-SXM4-40GB, CUDA 11.8, `--picos`, job 2380792 no gnx511): pico FP64 **8302 GFLOP/s** (85% dos 9,7 TFLOP/s teóricos), lançamento de kernel **2,6 µs**, cópia de 117 KiB em memória pageable **21 µs** (H2D) e **22 µs** (D2H).

----------------------------------------

**ESTADO ATUAL (v5, TILE = 128):** `forcas_tiles` com **TILE = 128** (`TILE ?= 128` no Makefile), padding `TILE_PAD = TILE+1` nas cópias por warp, reformulação **i12** (poupa 2 instruções FP64 por par: `su_par = i12 - i6` reutilizado em `f = (i12 + su_par) * i2`), divisão curta com Newton **cúbico**. **tempo_ciclo = 21,3 ms** (job 2383510, mediana de 20 corridas, VALIDAÇÃO OK) → **8,10x face à Fase 1** (0,1728 s). Detalhe em v5. Nota: a afinação de v5.2 mostrou que **TILE = 64** é mais rápido neste N = 5000 (18,881 ms, 9,15x, jobs 2385857/2385858 — ver v5.2); o default está em 128. Próximo passo planeado: MPI multi-GPU (v6).

========================================

v0 - Port ingénuo: só o kernel de forças na GPU

Motivo: ter um ponto de partida medido na GPU e saber quanto se ganha (ou perde) ao passar só o cálculo N² para a A100, mantendo tudo o resto como na Fase 1.

Abordagem: kernel `forcas_ingenuo` com 1 thread por partícula i, ciclo sobre todos os j ≠ i (N², sem 3.ª lei de Newton). Usa a mesma matemática da Fase 1 (uma divisão 1/r² por par, potências em árvore, fator 24 fora do ciclo). Em cada passo há 7 cópias entre CPU e GPU e o Verlet corre no CPU, em série. Blocos de 256 threads, que dão 20 blocos. Compilado com `nvcc -O3 -arch=sm_80` (CUDA 11.8). Densidade 35000, N = 5000, 201 passos. Job 2380818 (gnx510), com medianas de 10 corridas.

Resultados:

| Versão | Máquina | Tempo do ciclo | Tempo de kernel | Fora do kernel | Speedup face à Fase 1 |
|---|---|---|---|---|---|
| Fase 1 (OpenMP, 48 threads) | A64FX | 0,1728 s | — | — | 1,00x |
| v0 | A100 | 0,2111 s | 0,1816 s (86%, 904 µs por passo) | 29,5 ms | 0,82x |

Fora do ciclo: o arranque do contexto CUDA demora 0,284 s e o processo inteiro 0,690 s.

Contadores do kernel (ncu, 5 lançamentos, relógio fixo em 1095 MHz):

| Métrica | Valor |
|---|---|
| FLOPs FP64 por par | 34 (estimativa no papel: ~23) |
| GFLOP/s FP64 | 734 no ncu; 941 na corrida normal (FLOPs do ncu ÷ tempo do cudaEvent), ou seja 11% do pico medido |
| Compute SOL / Memory SOL | 12,7% / 3,6% |
| Ocupação alcançada / teórica | 12,3% / 50% |
| Registos por thread | 55 |
| Waves por SM | 0,05 (20 blocos para 108 SMs) |
| IPC por SM | 1,06 |
| Pipe FP64 (SMs ativos) | 70,6% |
| Hit rate L1 / L2 | 99,2% / 95,6% |
| Intensidade aritmética (DRAM / L2) | 7056 / 265 FLOP/B |
| Branches uniformes | 99,7% |
| Stalls (por instrução emitida) | wait 2,78; long scoreboard 1,55; math pipe throttle 1,11 |
| % do tempo de GPU em memcpy (nsys) | 2,9% (job 2380818) |
| Cópias / lançamentos por passo (nsys) | 7 / 1 |

- Só cerca de 20 dos 108 SMs têm trabalho (waves = 0,05), e nesses o pipe FP64 está a 70,6%. As contas batem: 70,6% × 20/108 ≈ 13%, que é o compute SOL de 12,7%.
- Os 55 registos por thread limitam a ocupação teórica a 50%.
- A memória não conta: 99% de hits na L1, 96% na L2 e intensidade aritmética muito acima do ridge da DRAM (8302 ÷ 1280 ≈ 6,5 FLOP/B; os 1280 GB/s vêm do Triad do ACA, medido no gnx516).
- O stall principal é "wait", ou seja, dependências de latência fixa entre instruções FP64. É a mesma cadeia RAW da Fase 1, agora na GPU.
- Há 34 FLOPs por par, e não ~23, porque a divisão FP64 da A100 se expande em recíproca seguida de iterações de Newton.

Validação: PASS. As médias são iguais à referência em todos os dígitos impressos. Nos 201 passos, T e KE coincidem em todos os dígitos impressos, P difere no máximo 3,7e-6 Pa e PE no máximo 1,0e-8 (job 2380818).

Conclusão: a v0 demora 22% mais do que a Fase 1 (0,2111 s contra 0,1728 s). A causa não é o kernel, que está a 70% do pipe FP64 onde corre: falta paralelismo, porque 88 SMs estão parados. Previsões para as próximas versões:
- Encher os 108 SMs (passo 4) deve dar cerca de 5x no kernel, de 181 ms para ~35 ms.
- Pôr os dados residentes (passos 2 e 3) só ataca os 29,5 ms fora do kernel.
- O tiling em shared (passo 5) deve ganhar pouco, porque a memória já não limita.

========================================

v1 - Paralelismo no ciclo j: K threads por partícula

Motivo: na v0 o kernel ocupava 86% do ciclo (181,6 ms), mas só 20 dos 108 SMs tinham trabalho (waves = 0,05), apesar de o pipe FP64 estar a 70,6% nos SMs ativos.

Abordagem: kernel `forcas_paralelo_j` com K = 16 threads por partícula. Cada thread percorre um em cada K valores de j, as somas do grupo juntam-se com `__shfl_down_sync` e só a lane 0 escreve o elemento i (sem atómicos nem data races). A matemática do par, as cópias e o Verlet são iguais aos da v0. Blocos de 256 threads, que dão 313 blocos. Compilado com `nvcc -O3 -arch=sm_80 -DK_POR_PART=16`; o kernel da v0 continua disponível com `-DKERNEL_V0`. Jobs: 2380833 (versão final, 10 corridas, gnx522), 2380831 (varredura de K, 10 corridas por K, gnx522) e 2380834 (diagnósticos, gnx511).

Resultados:

| Versão | Tempo do ciclo | Tempo de kernel | Fora do kernel | Speedup face à anterior | Speedup face à v0 | Speedup face à Fase 1 |
|---|---|---|---|---|---|---|
| v0 | 0,2111 s | 0,1816 s (86%, 904 µs por passo) | 29,5 ms | — | 1,00x | 0,82x |
| v1 | 0,0628 s | 0,0310 s (49%, 154 µs por passo) | 31,8 ms | 3,36x | 3,36x | 2,75x |

Intervalos (mín–máx) da v1: ciclo 60,7–68,7 ms, kernel 29,3–36,8 ms. Fora do ciclo: o arranque do contexto CUDA demora 0,293 s e o processo inteiro 0,562 s.

Varredura de K (job 2380831; K = 1 é o kernel da v0; contadores de 1 lançamento no ncu):

| K | threads | blocos | waves | ocupação alcançada | compute SOL | regs | tempo de kernel (mín–máx) | tempo do ciclo |
|---|---|---|---|---|---|---|---|---|
| 1 | 5000 | 20 | 0,05 | 12,3% | 12,7% | 55 | 181,0 ms (180,9–181,2) | 210,7 ms |
| 4 | 20 000 | 79 | 0,15 | 12,4% | 27,6% | 42 | 84,7 ms (83,0–91,2) | 114,8 ms |
| 8 | 40 000 | 157 | 0,29 | 18,1% | 52,1% | 42 | 44,1 ms (44,1–45,6) | 75,3 ms |
| **16** | 80 000 | 313 | 0,58 | 33,1% | 79,6% | 42 | **29,4 ms** (29,2–32,3) | **61,8 ms** |
| 32 | 160 000 | 625 | 1,16 | 45,0% | 82,7% | 42 | 33,0 ms (32,7–37,0) | 63,8 ms |

Escolha: K = 16, que tem o menor tempo de kernel e de ciclo. O job 2380834 confirma-o noutro nó, com 30 corridas de cada, alternadas: kernel 29,2 ms contra 32,7 ms e ciclo 62,2 ms contra 65,5 ms no K = 32.

Contadores do kernel (ncu, 5 lançamentos, relógio fixo em 1095 MHz):

| Métrica | Valor |
|---|---|
| FLOPs FP64 por par | 34 |
| GFLOP/s FP64 | 4643 no ncu; 5514 na corrida normal (FLOPs do ncu ÷ tempo do cudaEvent), ou seja 66% do pico medido |
| Compute SOL / Memory SOL | 79,8% / 24,2% |
| Ocupação alcançada / teórica | 33,1% / 62,5% |
| Registos por thread | 42 |
| Waves por SM | 0,58 (313 blocos para 108 SMs) |
| IPC por SM | 1,45 |
| Pipe FP64 (SMs ativos) | 82,6% |
| Hit rate L1 / L2 | 97,6% / 99,0% |
| Intensidade aritmética (DRAM / L2) | 7074 / 59 FLOP/B |
| Branches uniformes | 99,7% |
| Stalls (por instrução emitida) | long scoreboard 4,12; math pipe throttle 3,86; wait 3,36 |
| % do tempo de GPU em memcpy (nsys) | 14,3% |
| Cópias / lançamentos por passo (nsys) | 7 / 1 |

- Os 108 SMs passam a ter trabalho: o compute SOL sobe de 12,7% para 79,8% e o kernel fica 5,9x mais rápido.
- O kernel está perto do limite de cálculo: 82,6% do pipe FP64 e 66% do pico medido.
- O kernel já não domina: 31,0 ms contra 31,8 ms fora dele.
- A % de memcpy sobe de 2,9% para 14,3% porque o kernel encolheu; as cópias são as mesmas 7 por passo.

Porque é que o K = 4 só dá 2,1x com 4x mais threads (job 2380834, 1 lançamento no ncu):

| Por par | K = 1 | K = 4 |
|---|---|---|
| Instruções por par (média por thread) | 33,2 | 38,3 |
| FLOPs FP64 por par | 34 | 34 |
| Pipe FP64 (SMs ativos) | 70,5% | 38,9% |
| IPC por SM | 1,06 | 0,68 |
| Stalls: long scoreboard / wait / math pipe throttle | 1,55 / 2,78 / 1,12 | 5,44 / 3,29 / 0,83 |
| SMs ativos, em média | 19,5 | 76,8 |

- Medido: há 3,9x mais SMs ativos, mas o trabalho custa 1,8x mais ciclos de SM (14% mais instruções e IPC 36% mais baixo). 3,9 ÷ 1,8 ≈ 2,2x, que é o ganho medido no ncu.
- Medido: o que mais cresce é o long scoreboard (espera por leituras de memória), de 1,55 para 5,44.
- Medido (SASS): os dois kernels têm o ciclo desenrolado 4x. No da v0 o compilador partiu o ciclo em j < i e j > i, sem teste de j == i por par; no `forcas_paralelo_j` o teste e o salto ficam em cada par.
- Hipótese: o salto impede o compilador de adiantar as leituras do par seguinte, e com poucos warps por SM essa espera não é tapada. Testa-se tirando o salto.

Porque é que o K = 32 perde para o K = 16 nas corridas normais (job 2380834):

- Medido: num lançamento isolado no ncu, com relógio livre, os dois correm a 1408 MHz e o K = 32 é 4% mais rápido (138,7 µs contra 143,7 µs). Nas corridas normais fica 12% mais lento (162,5 µs contra 145,5 µs por passo).
- Medido: nas corridas normais a potência não passa de 166 W, com limite de 400 W, e não há nenhum motivo de throttle ativo com a GPU a trabalhar. Nas 119 amostras do K = 32 acima de 100 W o relógio está sempre a 1410 MHz.
- A hipótese do relógio ou da potência não se confirma. A causa fica em aberto. Limite do teste: a amostragem é de 20 ms e cada ciclo dura ~62 ms.

Validação: PASS. As médias são iguais à referência em todos os dígitos impressos. Nos 201 passos, T e KE coincidem em todos os dígitos impressos, P difere no máximo 4,2e-6 Pa e PE no máximo 1,0e-8 (job 2380833).

Conclusão: a hipótese confirmou-se em parte. O kernel ficou nos 31,0 ms, dentro dos ~24 a 35 ms previstos, e o compute SOL passou dos 70%. As waves não passaram de 1 (0,58) e não foi preciso: o pipe FP64 já está a 82,6%. O kernel (49%) e o resto do ciclo (51%) pesam agora quase o mesmo. O gargalo seguinte são os 31,8 ms fora do kernel (cópias, Verlet em série no CPU e `fprintf`), que a v2 ataca com os dados residentes na GPU.

========================================

v2 - Dados residentes na GPU e reduções na GPU

Motivo: na v1 o ciclo tinha 62,8 ms, dos quais 31,8 ms (51%) fora do kernel. Cronometrada sem profiler (job 2380838, 20 corridas, ciclo de 59,0 ms), essa parte são 29,7 ms: 18,2 ms em cópias (6,5 H2D e 11,8 D2H), 6,9 ms no Verlet em série no CPU, 1,0 ms na soma do PE, 0,7 ms no `fprintf` e 2,9 ms no resto (lançamento, eventos, sincronização).

Abordagem: r e v são copiados uma vez para a GPU, depois do `initialize`; as acelerações já nascem lá. O passo inteiro corre em 3 kernels: `verlet_parte1` (posições e meia velocidade), `forcas_paralelo_j` (igual ao da v1, K = 16) e `verlet_parte2` (resto da velocidade, paredes elásticas e somas). As paredes e o psum ficam na segunda parte, como na Fase 1, porque usam a velocidade já completa. PE, psum e Σv² reduzem-se com shuffle no warp, shared no bloco e 3 `atomicAdd` por bloco numa struct, zerada em cada passo com `cudaMemsetAsync`. Só essa struct (24 B) volta ao CPU em cada passo. Cada partícula é escrita por uma só thread. Blocos de 256 threads: 313 blocos nas forças e 20 em cada Verlet. Compilado com `nvcc -O3 -arch=sm_80 -DK_POR_PART=16`; a v1 continua disponível com `-DOFFLOAD_SO_FORCAS` (`make md_gpu SO_FORCAS=1`). Jobs: 2380839 (10 corridas, gnx522) e 2380840 (cronometragem sem profiler, 20 corridas, gnx504).

Resultados:

| Versão | Tempo do ciclo | Tempo de kernel | Fora do kernel | Speedup face à anterior | Speedup face à v0 | Speedup face à Fase 1 |
|---|---|---|---|---|---|---|
| v1 | 0,0628 s | 0,0310 s (49%, 154 µs por passo) | 31,8 ms | 3,36x | 3,36x | 2,75x |
| v2 | 0,0383 s | 0,0312 s (82%, 155 µs por passo) | 7,0 ms | 1,64x | 5,52x | 4,51x |

"Tempo de kernel" é só o kernel de forças, como nas versões anteriores; os dois Verlet contam em "fora do kernel". Intervalos (mín–máx) da v2: ciclo 37,3–41,6 ms, kernel 29,3–34,7 ms. Fora do ciclo: o arranque do contexto CUDA demora 0,303 s e o processo inteiro 0,544 s.

Decomposição do que fica fora do kernel de forças, sem profiler (v1: job 2380838; v2: job 2380840):

| Parcela | v1 | v2 |
|---|---|---|
| Cópias H2D | 6,5 ms | 0 (só antes do ciclo) |
| Cópias D2H | 11,8 ms | 0,5 ms * |
| Verlet, paredes e somas | 7,9 ms (CPU) | 2,3 ms (GPU) * |
| `fprintf` | 0,7 ms | 0,6 ms |
| Resto: lançamentos, memset, eventos, sincronização | 2,9 ms | 3,5 ms |
| Total | 29,7 ms | 6,9 ms |

\* Tempos de execução na GPU, tirados do nsys do job 2380839; o "resto" da v2 é o que falta para o total.

A mesma decomposição no nsys (v1: job 2380833; v2: job 2380839; o profiler aumenta os tempos da API):

| Medida no ciclo | v1 | v2 |
|---|---|---|
| Ciclo com o nsys | 77,5 ms | 49,3 ms |
| API `cudaMemcpy` H2D | 8,6 ms | 0 |
| API `cudaMemcpy` D2H, sem a espera pelos kernels | 18,8 ms | 3,2 ms |
| Transferência na GPU, H2D / D2H | 3,1 / 3,1 ms | 0 / 0,5 ms |
| API de lançamento, eventos e memset | 3,2 ms | 4,5 ms |
| CPU fora da API | 9,7 ms | 2,0 ms |
| GPU parada | 34,3 ms | 8,8 ms |
| Cópias por passo | 7 | 1 |
| Lançamentos por passo | 1 | 3 (+ 1 memset) |
| Tempo médio entre o fim de um kernel e o início do seguinte | 201,3 µs | 16,1 µs |

Contadores do kernel `forcas_paralelo_j` (ncu, 2 lançamentos, relógio fixo em 1095 MHz):

| Métrica | Valor |
|---|---|
| FLOPs FP64 por par | 34 |
| GFLOP/s FP64 | 4630 no ncu; 5477 na corrida normal (FLOPs do ncu ÷ tempo do cudaEvent), ou seja 66% do pico medido |
| Compute SOL / Memory SOL | 79,9% / 24,3% |
| Ocupação alcançada / teórica | 33,1% / 62,5% |
| Registos por thread | 42 |
| Waves por SM | 0,58 (313 blocos para 108 SMs) |
| IPC por SM | 1,45 |
| Pipe FP64 (SMs ativos) | 82,6% |
| Hit rate L1 / L2 | 97,6% / 99,4% |
| Intensidade aritmética (DRAM / L2) | 7085 / 59 FLOP/B |
| Branches uniformes | 99,7% |
| Stalls (por instrução emitida) | long scoreboard 4,11; math pipe throttle 3,86; wait 3,36 |
| % do tempo de GPU em memcpy (nsys) | 1,3% |
| Cópias / lançamentos por passo (nsys) | 1 / 3 |

- O que está fora do kernel desce de 31,8 para 7,0 ms, 4,5x menos, e o kernel de forças fica igual (31,0 contra 31,2 ms), como se queria para isolar o efeito.
- As cópias eram a maior parcela (18,2 ms): passam de 7 por passo para 1, de 24 B.
- Os Verlet custam 5,2 e 5,3 µs por passo na GPU (medianas do nsys), contra 34 µs por passo no CPU.
- Dentro do passo os kernels seguem-se com ~5,9 µs de intervalo. Entre passos o intervalo é de 36,5 µs, porque o CPU espera pelos escalares, faz o `fprintf` e só depois lança o passo seguinte.
- Dos 7,0 ms que sobram, cerca de metade são custos fixos de lançamento e sincronização (3,5 ms).

Validação: PASS. As médias são iguais à referência em todos os dígitos impressos. Nos 201 passos, T, KE e PE coincidem em todos os dígitos impressos e P difere no máximo 3,7e-6 Pa (job 2380839). A v1 compilada a partir do mesmo ficheiro dá as mesmas médias (job 2380840).

Conclusão: a hipótese confirmou-se, no limite de cima. Previa ~5 a 7 ms fora do kernel e um ciclo de ~35 a 38 ms; mediu-se 7,0 ms e 38,3 ms. A diferença para a conta de 4 a 6 ms são a execução dos dois Verlet (2,3 ms) e a espera entre passos. O kernel de forças volta a ser a maior fatia (82%) e é o gargalo seguinte.

Candidato para a versão seguinte: tirar do ciclo do kernel o teste `j == i`, que a v1 mediu no SASS em cada par. O número de operações FP64 por par não muda, por isso o limite é encher o pipe FP64, que está a 82,6%. Estimativa do ganho máximo: kernel de 31,2 para ~25,8 ms e ciclo de 38,3 para ~32,8 ms (1,17x). O ganho real deve ser menor, porque o pipe não chega aos 100%.

========================================

v3 - Divisão curta e menos um FP64 na força

Motivo: na v2 o kernel de forças é 82% do ciclo (31,2 ms de 38,3 ms). O perfil por instrução (job 2380844) mostra que a divisão 1/r² gasta 11 das 38,6 instruções por par (28,5%) e 5 dos 22 FP64: `MUFU.RCP64H`, 5 DFMA de Newton e 5 instruções de teste e salto para um slow path que nunca é executado. A linha da divisão tem 19,6% das amostras de stall.

Abordagem: duas alterações, só no `forcas_paralelo_j`:

1. Divisão curta: `1.0 / r2` passa a `rcp.approx.ftz.f64` (PTX) seguida de um passo de Newton cúbico (3 DFMA). Medido à parte em 262 M de valores (job 2383198), o erro relativo máximo é 1,1e-16 e 0,03% dos resultados diferem de `1.0/x`.
2. `s = 2·i6 − 1` em vez de `2·i2·i4 − 1`: o produto `i2·i4` já estava calculado no `i6`, por isso poupa 1 FP64 por par.

Tudo o resto é igual à v2: K = 16, blocos de 256 threads, 313 blocos. Compilado com `nvcc -O3 -arch=sm_80 -DK_POR_PART=16`; a v2 continua disponível com `make md_gpu DIV_IEEE=1` e a versão só com a divisão curta com `make md_gpu S_I4=1`. Job 2383204 (gnx510), 20 corridas de cada variante, alternadas, com a v2 recompilada como controlo.

Resultados (as três linhas são do mesmo job):

| Versão | Tempo do ciclo | Tempo de kernel | Fora do kernel | Speedup face à anterior | Speedup face à v0 | Speedup face à Fase 1 |
|---|---|---|---|---|---|---|
| v2 (controlo) | 0,0365 s | 0,0303 s (83%, 151 µs por passo) | 6,2 ms | — | 5,78x | 4,73x |
| só a divisão curta | 0,0344 s | 0,0274 s (80%, 136 µs por passo) | 7,0 ms | 1,06x | 6,14x | 5,03x |
| v3 (divisão curta + s) | 0,0330 s | 0,0264 s (80%, 131 µs por passo) | 6,5 ms | 1,11x (face à v2) | 6,41x | 5,24x |

Contribuição de cada alteração:

| Alteração | FP64 por par | Instruções por par | Kernel (mín–máx) | Ganho no kernel |
|---|---|---|---|---|
| v2 (controlo) | 22 | 38,6 | 30,3 ms (29,2–31,7) | — |
| + divisão curta | 20 | 33,4 | 27,4 ms (26,4–28,8) | 1,10x |
| + `s = 2·i6 − 1` | 19 | 34,4 | 26,4 ms (25,7–28,3) | mais 1,04x, dentro do ruído (os intervalos cruzam-se) |

Intervalos (mín–máx) do ciclo: 36,1–38,2 ms na v2, 32,8–36,1 ms só com a divisão curta e 32,7–34,9 ms na v3. A subida do tempo fora do kernel (6,2 → 7,0 ms, e 6,5 ms na v3) é variação entre corridas, porque esse código não mudou. Face aos 38,3 ms registados na v2 (job 2380839, outro nó) o speedup seria 1,16x, mas mistura a diferença entre nós. Fora do ciclo: o arranque do contexto CUDA demora 0,288 s; o tempo do processo inteiro não foi medido neste job.

Contadores do kernel `forcas_paralelo_j` (ncu, 5 lançamentos, relógio fixo em 1095 MHz):

| Métrica | Valor |
|---|---|
| FLOPs FP64 por par | 29 (v2: 34) |
| GFLOP/s FP64 | 4520 no ncu; 5524 na corrida normal (FLOPs do ncu ÷ tempo do cudaEvent), ou seja 67% do pico medido |
| Compute SOL / Memory SOL | 78,8% / 27,8% |
| Ocupação alcançada / teórica | 33,9% / 75% |
| Registos por thread | 40 |
| Waves por SM | 0,48 (313 blocos para 108 SMs) |
| IPC por SM | 1,47 |
| Pipe FP64 (SMs ativos) | 81,3% |
| Hit rate L1 / L2 | 97,6% / 98,9% |
| Intensidade aritmética (DRAM / L2) | 6029 / 50 FLOP/B |
| Branches uniformes | 99,5% |
| Stalls (por instrução emitida) | long scoreboard 4,75; math pipe throttle 3,77; wait 2,84 |
| % do tempo de GPU em memcpy (nsys) | 1,3% |
| Cópias / lançamentos por passo (nsys) | 1 / 3 |

- Por par, as instruções FP64 descem de 22 para 19 (14%) e o total de 38,6 para 34,4 (11%). No SASS cada divisão é `MUFU` + 3 DFMA, sem `CALL` nem slow path.
- O kernel fica 1,15x mais rápido (30,3 → 26,4 ms), quase o mesmo que a redução de FP64 (22 ÷ 19 = 1,16).
- O `s` tira 1 FP64 mas soma 1 instrução no total (33,4 → 34,4), porque o compilador carrega a constante 2,0 em cada par.
- O pipe FP64 não enche mais (82,3% → 81,3%): o ganho vem de haver menos trabalho.

Validação: PASS, com e sem o `s`. As médias são iguais à referência em todos os dígitos impressos. Nos 201 passos, T, KE e PE coincidem em todos os dígitos impressos e P difere no máximo 5,7e-6 Pa (job 2383204).

Conclusão: a hipótese confirmou-se em parte. O kernel desceu 3,9 ms, perto dos 4,2 ms estimados com a eficiência atual. O ciclo ganhou 1,11x, contra 1,13x estimados com a eficiência atual e um teto de 1,27x, que exigia encher o pipe FP64. Tirar o salto do slow path não o encheu. O gargalo seguinte continua a ser o número de FP64 do kernel (80% do ciclo), que a v4 ataca com a 3.ª lei de Newton por tiles em shared: metade dos pares, com teto estimado de 1,6x.

========================================

v4 - 3.ª lei de Newton por tiles

Motivo: na v3 o kernel de forças é 80% do ciclo (26,4 ms de 33,0 ms) e o pipe FP64 está a 81,3%, por isso o que falta cortar é trabalho. O kernel calcula cada par duas vezes: 25,0 M de pares e 476 M de instruções FP64 por passo.

Abordagem: kernel novo `forcas_tiles`. As partículas dividem-se em grupos de T e cada bloco de T threads trata um par de grupos (I, J) com I ≤ J; na diagonal só conta j > i. Cada thread soma +f em registos para o seu i e −f em shared para o j, com as posições do grupo J também em shared. No fim do tile as cópias dos warps juntam-se em árvore e somam-se às acelerações globais com 1 `atomicAdd` por partícula e componente, nos dois lados, mais 1 por partícula para a PE. As acelerações e `pe_i` vão a zero antes do kernel, com um só memset, já depois da `verlet_parte1`, que ainda usa as do passo anterior. A PE passa a usar o fator 8ε, como na Fase 1, em vez de 8ε·½, porque cada par conta uma só vez. O virial não existe neste código: a pressão vem do choque com as paredes e não muda.

Não há data races porque:

- cada warp escreve as forças em J na sua própria cópia;
- dentro do warp, no passo s a lane l usa j = (l + s) % T, ou seja, 32 j diferentes, e um `__syncwarp()` entre passos garante que a escrita de uma lane acaba antes de outra pegar no mesmo j;
- as cópias só se juntam depois de um `__syncthreads()`, e aí cada thread só mexe na sua coluna;
- entre blocos, as somas globais são atómicas.

Config: T = 128, 820 blocos de 128 threads (7,6 por SM), 15 KB de shared por bloco. Compilado com `nvcc -O3 -arch=sm_80 -DTILE=128`; a v3 continua disponível com `make md_gpu TILE=0`. Job 2383257 (gnx510), 20 corridas de cada variante, alternadas, com a v3 como controlo.

Resultados (as três linhas são do mesmo job):

| Versão | Tempo do ciclo | Tempo de kernel | Fora do kernel | Speedup face à anterior | Speedup face à v0 | Speedup face à Fase 1 |
|---|---|---|---|---|---|---|
| v3 (controlo) | 0,0329 s | 0,0262 s (80%, 130 µs por passo) | 6,7 ms | — | 6,42x | 5,25x |
| v4 (T = 128) | 0,0256 s | 0,0188 s (73%, 93 µs por passo) | 6,9 ms | 1,28x | 8,23x | 6,74x |
| T = 256 (só medição) | 0,0263 s | 0,0191 s (73%, 95 µs por passo) | 7,2 ms | 1,25x | 8,02x | 6,56x |

Intervalos (mín–máx): ciclo 32,7–36,2 ms na v3, 25,1–28,6 ms com T = 128 e 25,6–29,3 ms com T = 256; kernel 25,6–29,1, 18,5–21,4 e 18,8–20,9 ms. Fora do ciclo: o arranque do contexto CUDA demora 0,285 s; o tempo do processo inteiro não foi medido neste job.

Comparação de T (ncu, relógio fixo em 1095 MHz):

| Métrica | v3 | T = 128 | T = 256 |
|---|---|---|---|
| Blocos (por SM) | 313 (2,9) | 820 (7,6) | 210 (1,9) |
| Shared por bloco | 0 | 15 KB | 54 KB |
| FP64 por par calculado / por passo | 19 / 476 M | 22 / 277 M | 22 / 276 M |
| Instruções por par calculado / por passo | 34,4 / 859 M | 50,5 / 631 M | 50,3 / 629 M |
| Tempo do kernel no ncu | 160,4 µs | 114,1 µs | 116,1 µs |
| Compute SOL | 78,8% (job 2383204) | 65,3% | 64,1% |
| Pipe FP64 | 81,3% | 72,2% | 70,4% |
| Ocupação alcançada / teórica | 33,9% / 75% (job 2383204) | 32,3% / 62,5% | 21,9% / 25% |
| Stalls: barrier / short scoreboard | 0 / 0,46 | 0,25 / 2,05 | 0,35 / 1,95 |
| Conflitos de banco em shared | 0 | 29 751 | 9956 |
| Atómicos por passo (threads, contados pela decomposição) | 0 | 720 mil | 369 mil |

Escolha: T = 128. A diferença é pequena (2% no kernel, com intervalos que se cruzam), mas tem o mesmo sentido no kernel, no ciclo e no ncu, e cabe nos 48 KB de shared por omissão.

Contadores do kernel `forcas_tiles`, T = 128 (ncu, 5 lançamentos, relógio fixo em 1095 MHz):

| Métrica | Valor |
|---|---|
| FLOPs FP64 por par | 35 por par calculado (v3: 29), em metade dos pares |
| GFLOP/s FP64 | 3835 no ncu; 4698 na corrida normal (FLOPs do ncu ÷ tempo do cudaEvent), ou seja 57% do pico medido |
| Compute SOL / Memory SOL | 65,3% / 55,2% |
| Ocupação alcançada / teórica | 32,3% / 62,5% |
| Registos por thread | 40 |
| Waves por SM | 0,76 (820 blocos para 108 SMs) |
| IPC por SM | 1,64 |
| Pipe FP64 (SMs ativos) | 72,2% |
| Hit rate L1 / L2 | 11,9% / 97,2% |
| Intensidade aritmética (DRAM / L2) | 1565 / 33 FLOP/B |
| Branches uniformes | 98,3% |
| Stalls (por instrução emitida) | math pipe throttle 4,08; wait 2,81; short scoreboard 2,05 |
| % do tempo de GPU em memcpy (nsys) | 1,8% |
| Cópias / lançamentos por passo (nsys) | 1 / 3 (+ 2 memsets) |

- O FP64 por passo desce 42% (476 → 277 M) e o kernel fica 1,39x mais rápido (26,2 → 18,8 ms), menos do que os 1,72x que a redução de FP64 daria sozinha.
- Os acessos a shared aparecem nos contadores, mas não explicam sozinhos a perda de eficiência (ver a conclusão): 6,2 leituras e 3,2 escritas por par. O Memory SOL sobe de 27,8% para 55,2%, o short scoreboard (espera pela shared) de 0,46 para 2,05, e o pipe FP64 desce de 81,3% para 72,2%.
- O long scoreboard, o maior stall da v3 (4,75), quase desaparece (0,13): as posições vêm agora da shared.
- A sincronização e os conflitos de banco pesam pouco: barrier 0,25 e 0,03 M de conflitos em 3,7 M de instruções de shared.
- O hit rate da L1 cai para 11,9% porque quase só sobram na L1 as leituras iniciais de cada tile.

Validação: PASS nas três. As médias são iguais à referência em todos os dígitos impressos e iguais entre as 20 corridas. Nos 201 passos, T, KE e PE coincidem em todos os dígitos impressos e P difere no máximo 6,6e-6 Pa (job 2383257). Com os atómicos, P varia entre corridas no máximo 5,9e-6 Pa (v3: 1,2e-7 Pa) em 1,3e8 Pa; T, KE e PE não variam nos dígitos impressos.

Conclusão: a hipótese confirmou-se em parte. Previa-se um kernel de ~18 a 22 ms e um ciclo de ~25 a 29 ms, e mediram-se 18,8 e 25,6 ms. O ganho no ciclo (1,28x) fica abaixo do teto de 1,60x e dos 1,44x estimados com a eficiência atual, porque o pipe FP64 desceu de 81,3% para 72,2%. Essa perda não se explica só pela shared: num teste de register blocking (job 2383429), com 4 partículas i por thread os acessos a shared por par desceram de 9,4 para 2,5 e o Memory SOL para 15,0%, mas o pipe FP64 desceu para 66,3% e o kernel não ficou mais rápido (18,75 ms contra 18,52 ms). Nesse teste a ocupação alcançada caiu para 9,8%. A hipótese que fica, ainda por provar, é a latência com pouca ocupação: poucos warps por SM para esconder a espera de cada instrução. O kernel é 73% do ciclo e os custos fora dele já são 27% (6,9 ms). O gargalo seguinte a atacar são os custos fixos por passo (lançamentos, memsets e espera entre passos), na v5.

========================================

v5 - Kernels do Verlet juntos e forças durante o fprintf

Motivo: na v4 o tempo fora do kernel de forças é 27% do ciclo (6,9 ms de 25,6 ms). Em cada passo há 3 lançamentos, 2 memsets e 1 cópia, e no nsys a GPU fica parada 23 µs entre a cópia dos escalares e o passo seguinte, enquanto o CPU faz o `fprintf` e relança (job 2383257).

Abordagem: só muda o passo de tempo; o kernel de forças é o da v4.

1. Kernel novo `verlet_junto`: faz a segunda metade do passo atual (velocidades, paredes e somas) e a primeira metade do seguinte (posições e meia velocidade), e deixa as acelerações e `pe_i` a zero. Poupa 1 lançamento e o memset de 160 KB por passo.
2. Sobreposição: as forças do passo seguinte são lançadas logo a seguir à cópia dos escalares e correm enquanto o CPU faz o `fprintf`. A cópia passa a assíncrona, para memória pinned. No último passo não se lança nada a mais.
3. Medição: os `cudaEvents` do kernel de forças ficam atrás de `TEMPOS_KERNEL=1`. O `make md_gpu` e o `make run` compilam sem eles. É uma mudança na medição, não uma otimização.

Não há corrida entre o CPU e a GPU porque:

- o CPU só lê os escalares depois de um `cudaEventSynchronize` a seguir à cópia, por isso o `fprintf` usa sempre os valores do passo que acabou;
- a GPU só volta a escrever nessa memória na cópia do passo seguinte, que só é lançada depois do `fprintf`;
- o kernel de forças que corre entretanto não toca nos escalares, nem na GPU nem no CPU;
- na GPU tudo corre na mesma stream, pela ordem de lançamento.

Config: T = 128, 820 blocos de 128 threads nas forças; 20 blocos de 256 threads no `verlet_junto`. Compilado com `nvcc -O3 -arch=sm_80 -DTILE=128`; a v4 continua disponível com `make md_gpu PASSO_V4=1`, com o mesmo SASS. Job 2383510 (gnx504), 20 corridas de cada variante, alternadas: v4 e v5 sem eventos (tempo do ciclo) e as duas com eventos (tempo de kernel).

Resultados (mesmo job, ciclo medido sem eventos nas duas):

| Versão | Tempo do ciclo | Tempo de kernel | Fora do kernel | Speedup face à anterior | Speedup face à v0 | Speedup face à Fase 1 |
|---|---|---|---|---|---|---|
| v4 (controlo, sem eventos) | 0,0239 s | 0,0185 s (77%, 92 µs por passo) | 5,4 ms | — | 8,83x | 7,23x |
| v5 | 0,0213 s | 0,0198 s (93%, 98 µs por passo) | 1,5 ms | 1,12x | 9,90x | 8,10x |

Intervalos (mín–máx) do ciclo: 23,8–26,0 ms na v4 e 20,8–22,5 ms na v5, sem se cruzarem. O tempo de kernel vem das compilações com eventos (18,5–19,3 ms na v4 e 19,5–20,8 ms na v5) e o "fora do kernel" é a diferença entre as duas compilações. Na v5 o intervalo dos eventos inclui alguma espera pelo lançamento: numa corrida com eventos e nsys, os eventos dão 20,1 ms e o nsys 18,0 ms para o mesmo kernel. O kernel não mudou (mesmas instruções e mesmo tempo no ncu); com os 18,5 ms da v4, o tempo fora do kernel seria 2,8 ms (13%). A v0 foi medida com eventos.

Custo da medição (não conta como otimização): com os eventos, o ciclo sobe de 23,9 para 25,2 ms na v4 (1,05x) e de 21,3 para 22,6 ms na v5 (1,06x). No teste anterior (job 2383428) tinha sido 1,07x. Os ciclos da v0 à v4 registados acima incluem este custo.

Contadores do kernel `forcas_tiles` (ncu, 5 lançamentos, relógio fixo em 1095 MHz):

| Métrica | Valor |
|---|---|
| FLOPs FP64 por par | 35 por par calculado, em metade dos pares (igual à v4) |
| GFLOP/s FP64 | 3838 no ncu; 4458 na corrida normal (FLOPs do ncu ÷ tempo do cudaEvent, que aqui inclui espera), ou seja 54% do pico medido; 4945 (60%) no ncu com o relógio livre |
| Compute SOL / Memory SOL | 65,3% / 55,1% |
| Ocupação alcançada / teórica | 32,3% / 62,5% |
| Registos por thread | 40 |
| Waves por SM | 0,76 (820 blocos para 108 SMs) |
| IPC por SM | 1,64 |
| Pipe FP64 (SMs ativos) | 72,2% |
| Hit rate L1 / L2 | 11,9% / 97,2% |
| Intensidade aritmética (DRAM / L2) | 1566 / 33 FLOP/B |
| Branches uniformes | 98,3% |
| Stalls (por instrução emitida) | math pipe throttle 4,08; wait 2,81; short scoreboard 2,05 |
| % do tempo de GPU em memcpy (nsys) | 1,8% |
| Cópias / lançamentos por passo (nsys) | 1 / 2 (+ 1 memset) |

Nota sobre o relógio: os tempos do ncu (114 µs) são maiores do que os da corrida normal (92 µs por passo na v4) porque o ncu fixa a GPU no relógio base. Medido neste job com o mesmo kernel: 114,3 µs a 1,09 GHz com o relógio fixo e 88,8 µs a 1,41 GHz com `--clock-control none`, com os mesmos ~125 mil ciclos. Os ~3 µs que faltam até aos 92 são do intervalo entre eventos. O nsys não fixa o relógio, mas os seus tempos também dependem dele: o mesmo kernel deu 115,4 µs numa corrida e 89,7 µs noutra, e o nvidia-smi mostra o relógio a subir de 735 para 1410 MHz ao longo das corridas.

- O ciclo desce 2,6 ms (13 µs por passo) sem mexer no kernel de forças.
- Os dois kernels do Verlet somavam 10,7 µs por passo e o `verlet_junto` demora 5,7 µs; o memset de 4,5 µs desaparece (nsys).
- A pausa da GPU a seguir à cópia desce de 19,5 para 8,1 µs por passo (nsys): as forças já estão na fila quando o CPU recebe os escalares.

Validação: PASS nas quatro compilações. Nos 201 passos, face à referência, T, KE e PE coincidem em todos os dígitos impressos e P difere no máximo 6,8e-6 Pa (5,1e-6 na v5). Ficheiros de saída da v4 e da v5, 20 corridas de cada: `cp_average.txt` e `cp_traj.xyz` são iguais byte a byte; no `cp_output.txt`, T, KE e PE são iguais em texto, P difere no máximo 8,1e-6 Pa em 1,3e8 Pa e a energia total 1e-8. É a variação que cada versão já tem entre corridas, por causa da ordem dos atómicos (P: 6,7e-6 na v4 e 8,1e-6 na v5; energia total: 1e-8 na v4).

Conclusão: a hipótese confirmou-se, com um ganho maior do que o previsto: esperava-se um ciclo de ~22,9 ms e 1,08x, e mediram-se 21,3 ms e 1,12x. A causa da diferença para o teste anterior não foi isolada (outro nó, e aqui o último passo não lança forças a mais). O gargalo volta a ser o kernel de forças, com ~87% do ciclo e o pipe FP64 a 72,2%. Há só 0,76 waves por SM, ou seja, os 820 blocos não chegam para encher a GPU. A v6 deve testar a hipótese da latência com pouca ocupação, por exemplo com T = 64 (3160 blocos), sabendo que os atómicos por passo sobem de 720 mil para ~1,4 milhões.

========================================

v5.1 - Teste: __syncwarp() a cada TILE/32 passos no forcas_tiles (rejeitada)

Hipótese: no ciclo `s` do `forcas_tiles`, com `j = (lane + s) % TILE` as escritas no mesmo j ocorrem em passos consecutivos, obrigando a um `__syncwarp()` por passo. Com `j = (lane*P + s) % TILE` (P = TILE/32 = 2 em T = 64), cada j só volta a ser escrito P passos depois, pelo que bastaria sincronizar a cada P passos (metade dos syncwarp). Esperava-se algum ganho no stall de barreira (0,38 no ncu).

Config: T = 64, P = 2, resto igual à v5. Job 2385863, mediana de 10 corridas: **24,94 ms** de ciclo (vs 18,88 ms da v5), validação OK. Job 2385864 (código revertido, só para confirmar o baseline): **18,90 ms**, validação OK.

Conclusão: rejeitada. O acesso strided a `xj/yj/zj` e às cópias por warp (stride 2 em doubles = salto de 16 bytes) quadruplica os conflitos de bank da shared, e isso custa mais do que a metade dos syncwarp. O stall de barreira era irrelevante (0,38); o gargalo continua a ser o pipe FP64 (76,9%) com pouca ocupação. Código revertido para `j = (lane + s) & (TILE-1)` com sync por passo.

========================================

v5.2 - Refinamentos do forcas_tiles (TILE=64, padding, reformulação i12) — afinação medida (TILE=64); o estado atual do código está em TILE=128 (v5)

Feito depois da v5 (T = 128, 19,8-21,3 ms), por esta ordem:

1. **Usar TILE = 64** (varredura de TILE, todas VALIDAÇÃO OK): T = 32 → 21,007 ms (job 2385847), **T = 64 → 20,730 ms (job 2385833)**, T = 128 → 21,413 ms (job 2385789). **T = 64 escolhido** (`TILE ?= 64` no Makefile): dá 3160 blocos de 64 threads, que enchem melhor os 108 SMs sem o custo de shared dos tiles maiores.
2. **Padding anti bank-conflict** nas cópias por warp: `TILE_PAD = TILE + 1` no stride das cópias (`copias[warp][comp][j]`). Job 2385855: 19,110 ms (vs 20,730 ms sem padding, job 2385833 → −7,8%).

   Como funciona o padding:
   - A shared memory da A100 tem **32 banks de 4 bytes** (128 B por ciclo). O hardware serve uma word (4 B) por bank por ciclo; se várias lanes de um warp precisam do mesmo bank no mesmo ciclo, o acesso serializa (conflito N-way → N ciclos).
   - Um `double` ocupa 8 B = **2 banks**, por isso um acesso de warp a doubles faz sempre pelo menos 2 ciclos (o pedido parte-se em dois meio-pedidos de 32 bits).
   - O layout das cópias é `copias[warp][comp][j]`: a sub-array (w, c) começa no offset `(3w + c) * STRIDE` doubles. **Sem padding, STRIDE = TILE = 64 doubles = 128 words ≡ 0 (mod 32 banks)** — por ser potência de 2, todos os 3·WARPS_TILE sub-arrays começam no bank 0, perfeitamente alinhados uns sobre os outros (aliasing de stride potência de 2, o problema clássico).
   - Onde isso morde: na junção em árvore das cópias, `copias[(3w+c)·S + t] += copias[(3(w+passo)+c)·S + t]` — cada lane toca dois endereços cuja diferença é `3·passo·S` doubles; com S = 64 essa diferença é múltiplo de 32 words, ou seja, **ambos os operandos caem no mesmo bank** e o read-modify-write serializa. O mesmo acontece nos acessos às 3 componentes no fim do kernel.
   - **Com `TILE_PAD = TILE + 1 = 65**: stride = 65 doubles = 130 words ≡ 2 (mod 32), logo a sub-array k começa no bank `2k mod 32` — as cópias espalham-se pelos 32 banks e os acessos emparelhados deixam de colidir.
   - `xj/yj/zj` não precisam de padding: só são lidos com j consecutivo pelas lanes (um único array por instrução), onde o padrão 2-way de doubles consecutivos já é o mínimo inevitável.
3. **Poupar 2 instruções por par (reformulação i12)** no ciclo de pares dos dois kernels de forças: `su_par = i12 - i6` (= i6*(i6-1), a energia do par) é reutilizado no cálculo da força, `f = (i12 + su_par) * i2` — **6 ops FP64 por par em vez de 8, ou seja menos 2 instruções por par**, matematicamente equivalente.
4. **NEWTON_QUAD testado e revertido**: `inverso()` com 1 passo de Newton quadrático (`fma(y,e,y)`) em vez do cúbico (`fma(y, fma(e,e,e), y)`). Validação PASS mas sem ganho de tempo → cúbico fica por omissão (`NEWTON_QUAD ?=` vazio no Makefile; `DIV_IEEE` continua disponível para voltar a 1.0/x).

Testes rejeitados nesta fase: 3.ª lei com `atomicAdd` por par (232-657 ms, contenção), fusão dos kernels com `grid.sync` (37 ms), `__launch_bounds__(TILE, 2048/TILE)` para forçar 32 registos (jobs 2385827/2385854: 21,507/21,531 ms — spills, revertido).

**Melhor resultado medido nesta afinação (TILE=64):** jobs 2385857 e 2385858 (TILE=64 + padding + i12 + Newton cúbico, `METRICAS=all`), medianas de 10 corridas:

| Métrica | Valor |
|---|---|
| tempo_ciclo_s | **18,881 ms** (2385857) / 18,885 ms (2385858) |
| tempo_contexto_s | ~0,23 s (fixo, medido à parte) |
| tempo total do processo | ~0,37-0,43 s por run (resumo.txt) |
| Speedup face à Fase 1 (0,1728 s, A64FX 48 threads) | **9,15x** |
| Validação | OK (todas as métricas dentro da tolerância) |

Reconfirmação do estado atual sem alterações de código: job 2385864 → 18,896 ms, VALIDAÇÃO OK; job 2385892 (outro nó, contexto 0,350 s) → 20,787 ms mediana (mín 19,286 ms), VALIDAÇÃO OK — a subida da mediana é variação do nó, não do código (md5 do `MD.cu` igual, `df20ea58...`).

Nota sobre N: o **TILE = 64 foi afinado para N = 5000** (nt = 79 tiles → 3160 blocos, que enchem os 108 SMs). Para outro N o nº de blocos `nt*(nt+1)/2` e a shared por bloco mudam, e o TILE ótimo pode ser outro — re-afinar com varredura de TILE. O **`TILE_PAD = TILE+1` é transversal a N**: depende só de TILE (o layout da shared e os bank conflicts não mudam com N; N só entra no nº de tiles e no tile parcial final via `jmax`/`tem_i`/`tem_j`).

Contadores do ncu (job 2385857, kernel `forcas_tiles`):

| Métrica | Valor |
|---|---|
| Compute SOL / Memory SOL | 73,6% / 66,4% |
| Ocupação teórica / alcançada | 49,8% / 75% |
| Registos por thread | 40 |
| Pipe FP64 ativo | 76,9% (71,8% em elapsed) |
| Stalls (por instrução emitida) | math pipe throttle 8,58; wait 2,87; short scoreboard 1,39; barrier 0,38 |

Conclusão: o kernel está compute-bound no pipe FP64 e limitado por latência com pouca ocupação (stall math dominante). Os custos fora do kernel são ~2,5 ms do ciclo (lançamentos, memset, sync, fprintf).

========================================

v6 - MPI multi-GPU (análise e plano; por implementar)

Onde o MPI pode ganhar: o kernel de forças é ~87-93% do ciclo (16,4 ms dos 18,9 ms), compute-bound no FP64 → é a parte que escala com mais GPUs. Os ~2,5 ms de custos fixos por passo (lançamentos, memset, sync de eventos, fprintf) não dividem — esse é o piso (~2,5 ms). Com 1 GPU o MPI não traz nada (a GPU única já está saturada).

O código não tem cutoff (all-pairs N²), logo cada rank precisa de todas as posições. Duas decomposições:

| Opção | Decomposição | Trabalho por rank | Comunicação por passo |
|---|---|---|---|
| A (simples) | split das partículas i; cada rank calcula as suas N/P contra todos os j | N²/P pares (sem 3.ª lei) | Allgather de r (3·N·8 = 120 KB) + Allreduce de 3 escalares |
| B (recomendada) | split dos blocos (I,J) do `forcas_tiles` pelos ranks, mantendo o triângulo I≤J global; as contribuições −f em tiles remotos voltam por allreduce | N²/(2P) pares | Allgather de r (120 KB) + Allreduce de f (120 KB) = 240 KB |

Estimativas (201 passos, ciclo atual 18,9 ms ≈ 94 µs/passo):

- **1 nó × 4 GPUs (NVLink, MPI GPU-aware):** compute ~23 µs/passo + comm 240 KB (~1-2 µs de banda + ~5-10 µs de latência, escondida sob o kernel do passo anterior pela pipeline da v5) → ~30-35 µs/passo → ciclo ≈ **6-7 ms**, ou seja **~25-28x face aos 0,1728 s do A64FX**.
- **2 nós × 8 GPUs (InfiniBand NDR ~25 GB/s):** 240 KB ≈ 10 µs + latência ~10-20 µs por passo, já comparável ao compute (94/8 ≈ 12 µs) → ~6 ms, **sem ganho face a 4 GPUs com N=5000**. Só compensa com N maior (comm cresce em N, compute em N²) — testar com `NPART=20000`.

Pontos de implementação:

- MPI GPU-aware (OpenMPI com CUDA) com `MPI_Iallgather`/`MPI_Iallreduce` assíncronos sobre ponteiros device, lançados logo após o `verlet_junto` (que produz r do passo seguinte) e sobrepostos ao `forcas_tiles` do passo corrente; se não houver CUDA-aware, staging por memória pinned (como o `h_soma`).
- `cudaSetDevice(rank local)`; sbatch com `--nodes=1 --ntasks=4 --gpus=4` e `srun ./md_gpu_mpi`; alvo novo no Makefile com `mpic++`/`nvcc` + `-lmpi`; job script `job_gpu_mpi.sh`.
- Init determinístico: `rand()` sem seed dá a mesma sequência em todos os ranks; cada rank gera N e guarda só a sua fatia (ou broadcast do rank 0).
- I/O só no rank 0: pe/psum/v2 chegam a todos por Allreduce do `d_soma` (24 B); a tolerancia da validação (1e-4) absorve a mudança de ordem da soma (~1e-6 observado com os atómicos).
- Validação deve continuar PASS; a trajetória/médias comparam dentro da tolerancia habitual.

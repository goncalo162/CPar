# Versões do MD em GPU (Fase 2)

Referência de todas as versões: a versão final da Fase 1 (OpenMP, struct `fp[t]`), **0,1728 s** a 48 threads no A64FX.

Valores medidos do nó (A100-SXM4-40GB, CUDA 11.8, `--picos`, job 2380792 no gnx511): pico FP64 **8302 GFLOP/s** (85% dos 9,7 TFLOP/s teóricos), lançamento de kernel **2,6 µs**, cópia de 117 KiB em memória pageable **21 µs** (H2D) e **22 µs** (D2H).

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

v4 - 3.ª lei de Newton com tiles (testada e rejeitada)

Motivo: na v3 o kernel de forças é 80% do ciclo (26,4 ms de 33,0 ms). A 3.ª lei de Newton reduz os pares de N² para N(N-1)/2, com teto teórico de ~1,6x no kernel.

Abordagem: kernel `forcas_3lei_tiles` com grid 2D de tiles (bi, bj), bi <= bj. Cada bloco processa um par de tiles: carrega o tile bj em shared memory, cada thread tem um i único no tile bi e calcula pares com j > i (na diagonal) ou todos os j do tile bj. A força +f acumula em registos para i, -f para j.

Três variantes testadas (todas sem data races — todos os acessos partilhados usan atomicAdd):

| Variante | Descrição | Job | Ciclo | Kernel | Validação |
|---|---|---|---|---|---|
| v4a | atomicAdd em shared por par para j (TILE=256) | 2384461 | 656,9 ms | 649,8 ms | PASS |
| v4b | atomicAdd direto na global por par para j | 2384462 | 390,9 ms | 383,8 ms | PASS |
| v4c | shared privatizada por warp (TILE=128, 4 warps), 1 atomic global por partícula no fim | 2384475 | 232,1 ms | 225,2 ms | PASS* |

\* v4c: validação com erro de parsing num campo (decimal.InvalidOperation), Total Time OK.

Resultados (medianas de 10 corridas, A100-SXM4-40GB):

| Métrica | v3 (job 2384458) | v4a (2384461) | v4b (2384462) | v4c (2384475) |
|---|---|---|---|---|
| tempo_ciclo_s | 0,0331 | 0,6569 | 0,3909 | 0,2321 |
| tempo_kernel_forcas_s | 0,0259 | 0,6498 | 0,3838 | 0,2252 |
| tempo_contexto_s | 0,2858 | 0,2837 | — | 0,2789 |
| Speedup face à Fase 1 (0,1728 s) | 5,24x | 0,26x | 0,44x | 0,75x |

Conclusão: **rejeitada**. Todas as variantes da 3.ª lei ficam piores que a v3. A causa é a contenção dos atomicAdd FP64: mesmo na melhor variante (v4c, warp-priv), são ~400K atomicAdd na global por passo, e o custo supera a poupança de metade dos pares. Confirma a previsão do documento "Notas da A100": "Atómicos da 3.ª lei de Newton: 12,5 M atomicAdd FP64 por componente e por passo, com contenção — provavelmente pior do que fazer N²". A v3 (N² sem 3.ª lei) permanece a melhor versão.

========================================

v5 - Remoção do teste j == i do ciclo interno

Motivo: o documento previa que o salto `if (j == i) continue;` em cada par impedia o compilador de adiantar as leituras do par seguinte (medido no SASS da v1). Sem o salto, o loop parte-se em dois: `j < i` e `j > i`, sem branch por par.

Abordagem: em `forcas_paralelo_j`, substituir o loop único com teste por dois loops: `for (j = lane; j < i; j += K)` e `for (j = j2; j < n; j += K)` onde `j2` é o primeiro valor da sequência lane, lane+K, ... superior a i. Atenção: a primeira tentativa usou divisão inteira truncada (`(i-lane)/K`) que falhava quando lane > i (salta pares legítimos → NaN no output, job 2384529). Corrigido com `while (j2 <= i) j2 += K_POR_PART` (job 2384558).

Resultados (medianas de 10 corridas, A100-SXM4-40GB):

| Métrica | v3 (job 2384458) | v5 (job 2384558) | Ganho |
|---|---|---|---|
| tempo_ciclo_s | 0,0331 | 0,0300 | 1,10x |
| tempo_kernel_forcas_s | 0,0259 | 0,0236 | 1,10x |
| tempo_contexto_s | 0,2858 | 0,2284 | — |
| Processo total (mediana) | 0,537 s | 0,388 s | 1,38x |
| Speedup face à Fase 1 (0,1728 s) | 5,24x | 5,76x | — |

Validação: PASS em todos os campos (T, P, PV/nT, Z, V, N com dif 0.000e+00), job 2384558.

Conclusão: confirmada a hipótese do documento. Tirar o branch `j == i` do loop deu 10% no kernel (25,9 → 23,6 ms) e no ciclo (33,1 → 30,0 ms), sem alterar o número de FP64 por par. A v5 é a melhor versão até agora: 30,0 ms de ciclo, 5,76x face à Fase 1.

========================================

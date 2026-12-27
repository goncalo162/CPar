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

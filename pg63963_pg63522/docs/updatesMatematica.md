# Potential fundido no computeAccelerations

## Problema encontrado:

O Potential() é um segundo ciclo O(N²) (12.5 M pares por passo) que repete o trabalho do computeAccelerations():
os mesmos dx, dy, dz, o mesmo r2 e a mesma 1/r2 (frecpe + Newton), sobre as mesmas posições. As posições não mudam
entre os dois no ciclo principal. Além disso, é mais uma região paralela por passo, com fork, barreira e redução.

## Solução proposta:

Calcular a energia de cada par dentro do ciclo das forças, reutilizando o inv2 que já existe.
O Potential() passa só a devolver o valor guardado. Como o ciclo das forças percorre todos os pares i ≠ j (cada par 2 vezes)
, a soma já é o “2 × Pot” do original, e basta multiplicar por 4ε. Para j == i, inv2 = 0, logo a contribuição é 0.

|                  | Tempo total     | CPI    | #I      | Ciclos  | L1 miss | L2 miss | Ops FP  | % ocupação de cores |
| ---------------- | --------------- | ------ | ------- | ------- | ------- | ------- | ------- | ------------------- |
| Antes do update  | 0.468 s         | 1.174  | 36.22 G | 42.52 G | 650.1 M | n/d     | 49.23 G | 94.6 %              |
| Depois do update | 0.408 s         | 1.289  | 28.46 G | 36.68 G | 486.5 M | n/d     | 42.97 G | 93.6 %              |
| Ganho            | −12.8 % (1.15×) | +9.8 % | −21.4 % | −13.7 % | −25.2 % | n/d     | −12.7 % | −1.0 pp             |

# Dependências RAW

## Problema encontrado:

Depois das fusões, o computeAccelerations ocupa ~90% do tempo, mas corre muito abaixo do que o A64FX consegue: IPC de 0.78
(36.7 G ciclos para 28.5 G instruções). A memória não é o problema (miss rate da L2 de 0.22% no `perf annotate` os loads têm só ~1.9% das amostras cada)

O problema são as dependências RAW dentro de cada par (i, j). O cálculo de um par é uma cadeia em que cada instrução precisa do resultado da anterior:

`load → dx,dy,dz → r2 → 1/r2 (frecpe + 2 Newton do GCC) → inv2 (o nosso Newton) → inv4 → inv8 → inv14 → f → fx += dx·f`

São ~16 operações em série, a ~9 ciclos de latência cada (FMA no A64FX), ≈ 150 ciclos por par. Os pares j são independentes entre si,
mas com ~37 instruções por iteração a janela fora-de-ordem do A64FX só consegue ter ~3–4 iterações em curso ao mesmo tempo.
Cada iteração vetorial (8 pares) demora assim ~50 ciclos. No `perf annotate`, ~84% das amostras do kernel estão nas 7 instruções
da cauda da cadeia (`inv4 → … → ×inv8 → fmla`, com 17.0% e 17.4% nas duas últimas): o CPU está parado à espera do passo anterior.

A dependência dentro de um par é verdadeira (vem da própria matemática) e não se pode eliminar. O que se pode fazer é
(1) encurtar a cadeia
(2) dar ao CPU mais trabalho independente enquanto espera.

## Solução proposta:

### 1. Potências em árvore (encurtar a cadeia)

Em vez de `inv4 → inv8 → inv14 → f` em série, as potências calculam-se em ramos independentes a partir do `inv2`, e são partilhadas entre a força e a energia:

- nível 1: `2·inv2` e `inv4`
- nível 2: `inv6 = inv4·inv2`, `inv8 = inv4²` e `s = 2·inv2·inv4 − 1`
- nível 3: `f = inv8·s = 2/r¹⁴ − 1/r⁸` e `u = inv6·(inv6 − 1) = 1/r¹² − 1/r⁶`

O fator 24 sai do ciclo e aplica-se uma vez por partícula (`Σ dx·24·f = 24·Σ dx·f`).
A energia usa σ = ε = 1, que as forças originais já assumiam.
A cadeia depois do `inv2` passa de 5 para 4 passos (força e energia) e o ciclo perde 4 instruções FP.

### 2. Fissão do ciclo j por blocos (pipelining manual)

O ciclo j é partido em blocos de `BLK` elementos, e cada bloco passa por 3 ciclos curtos:

1. `r2` → guardado em `r2v[]`
2. `1/r2` + Newton → guardado em `inv2v[]`
3. potências em árvore + acumulação de `fx, fy, fz, ui`

Cada ciclo tem só 14–23 instruções e uma cadeia de 4–7 passos, por isso a janela do CPU consegue ter muitas mais iterações independentes em curso.
A latência de cada par continua lá, mas fica escondida por outros pares.
Os temporários (2 × BLK doubles) são privados de cada thread (declarados dentro da região paralela),
por isso não há data races, e com BLK = 512 ocupam 8 KB (cabem na L1 de 64 KB).

Tentou-se também o software pipelining automático do GCC (`-fmodulo-sched`).
O GCC 15 consegue aplicá-lo ao ciclo, mas só sobrepõe 2 iterações (`SMS succeeded 6 2`) e o ganho foi de apenas 1.8%, o que justifica fazê-lo à mão.
Desenrolar o ciclo (`--param aarch64-vect-unroll-limit`, `#pragma GCC unroll`) não teve efeito, e múltiplos acumuladores não atacam o problema

## Tabela comparativa

48 threads, `OMP_PROC_BIND=close`, `OMP_PLACES=cores`, BLK = 512. Validado com `valida_casas`.

|                                 | Tempo total | CPI   | #I       | Ciclos   | L1 miss | L2 miss | Ops FP   | % ocupação de cores |
| ------------------------------- | ----------- | ----- | -------- | -------- | ------- | ------- | -------- | ------------------- |
| Fusão                           | 0.408 s     | 1.289 | 28.46 MM | 36.68 MM | 486.5 M | n/d     | 42.97 MM | 93.6 %              |
| Uso de flags (`-fmodulo-sched`) | 0.401 s     | 1.232 | 29.28 MM | 36.06 MM | 486.1 M | n/d     | 42.96 MM | 93.7 %              |
| Árvore + Pipelining             | 0.308 s     | 0.686 | 39.44 MM | 27.05 MM | 487.3 M | n/d     | 43.09 MM | 91.4 %              |
| Speedup (Fusão → A+P)           | 1.32×       | 1.88× | 0.72×    | 1.36×    | 0.998×  | n/d     | 0.997×   | −2.2 pp             |

Executam-se mais 39% de instruções (loads/stores dos temporários e overhead dos 3 ciclos), mas o IPC passa de 0.78 para 1.46: o mesmo trabalho FP (43 G) faz-se em menos 26% de ciclos.
As L1 loads quase triplicam sem aumento de misses, porque os temporários vivem na L1.
Foi escolhido uso de blocos com 512 pois ocupa 20 KB dos 64 KB da L1. Ganhos de subir não sao estavaies devido ao uso da L1.
Com o kernel mais rápido, a sincronização ganha peso (barreiras de ~7% para 11.3% do tempo), como prevê a lei de Amdahl.

# VelocityVerlet reduction

## Problema encontrado

Depois de otimizar o kernel das forças, o perf passou a mostrar que uma fatia grande do tempo já não era cálculo: 11.1% em barreiras
(`gomp_team_barrier_wait_end`, `gomp_barrier_wait_end`) e 3.8% em locks/atómicos. Instrumentámos cada região paralela com `omp_get_wtime()`
e encontrámos a maior espera no 2.º ciclo do VelocityVerlet: 17.6 ms, 6.5% do ciclo principal. É mais do que no próprio computeAccelerations(3.6%).

A causa estava no `reduction(+ : psum, v2sum)`. Com uma só variável, o GCC combina a redução com uma instrução atómica (`cas`).
Protege a combinação final com um mutex global (`GOMP_atomic_start`/`GOMP_atomic_end`),
o que confirmámos no assembly de `VelocityVerlet._omp_fn.1`. No fim do ciclo, as 48 threads entram nesse mutex uma de cada vez, cerca de 73 µs por passo.

## Solução proposta

Substituir a redução do OpenMP por somas parciais por thread:

- Cada thread acumula `ps` e `v2` em variáveis locais (privadas) durante o `omp for`.
- No fim, cada thread escreve os seus dois valores na sua própria linha de `parciais[t]`.
- Depois da barreira implícita do fim do `parallel`, a thread master soma as 48 linhas.

Cada linha de `parciais` tem 32 doubles (256 B), que é exatamente uma linha de cache do A64FX, e o array está alinhado a 256 B.
Assim não há false sharing.
Também não há data races: cada thread só escreve na sua linha, e a leitura só acontece depois da barreira.
O `omp for` fica com `nowait`, porque a barreira do fim do `parallel` já garante a sincronização.

|                              | Tempo total    | CPI    | #I      | Ciclos  | % computeAccelerations | % barreiras | % mutex/atómicos | % ocupação de cores |
| ---------------------------- | -------------- | ------ | ------- | ------- | ---------------------- | ----------- | ---------------- | ------------------- |
| `reduction(+ : psum, v2sum)` | 0.308 s        | 0.686  | 39.44 G | 27.05 G | 84.7 %                 | 11.1 %      | 3.8 %            | 91.4 %              |
| Somas parciais por thread    | 0.297 s        | 0.629  | 41.41 G | 26.05 G | 85.4 %                 | 13.5 %      | 0.6 %            | 91.4 %              |
| Ganho                        | −3.6 % (1.04×) | −8.3 % | +5.0 %  | −3.7 %  | +0.7 pp                | +2.4 pp     | −3.2 pp          | 0 pp                |

# Desequilíbrio da thread master (cache L1)

## Problema encontrado

Após as somas parciais no VelocityVerlet, a medição por thread mostrou a thread 0 8.5% mais lenta no computeAccelerations (0.239 s contra 0.220 s), e as outras 47 ficavam à espera dela na barreira.

A causa são conflitos de conjunto na L1 do A64FX (64 KB, 4 vias, conjuntos que se repetem a cada 16 KB). Os temporários `r2v`/`inv2v` vivem na stack de cada thread. Nas threads 1 a 47 caem sempre nos mesmos conjuntos, mas na thread 0 (stack principal) o endereço depende de quem chama a função. Com a nova frame do VelocityVerlet, passaram a disputar os mesmos conjuntos que `rx`/`ry`/`rz`: 5 fluxos para 4 vias.

## Solução proposta

Alinhar os temporários a 16 KB, para que fiquem nos mesmos conjuntos em todas as threads:

    struct { double r2v[BLK]; double inv2v[BLK]; } tmp __attribute__((aligned(16384)));

|        | Tempo total | t0 (forces) | Desequilíbrio | Espera em barreiras |
| ------ | ----------- | ----------- | ------------- | ------------------- |
| Antes  | 0.279 s     | 0.236 s     | 7.2 %         | 25.2 ms             |
| Depois | 0.272 s     | 0.224 s     | 1.6 %         | 14.9 ms             |
| Ganho  | −2.5 %      | −5.1 %      | −5.6%         | −41 %               |

# Tiling em i (duas partículas por iteração)

## Problema encontrado

Os arrays `rx`/`ry`/`rz` (120 KB) não cabem na L1 (64 KB). Para cada partícula i, os 5000 j voltavam a ser lidos da L2.
Cerca de 486 M falhas de L1, concentradas na fase 1. Na fase 3, cada acumulador (`fx`, `fy`, `fz`, `ui`) formava uma única
cadeia de dependências: cada FMA esperava 9 ciclos pela anterior.

## Solução proposta

Cada iteração do `omp for` passa a tratar duas partículas (i e i+1) contra o mesmo bloco de j:

- cada `rx`/`ry`/`rz[j]` é carregado uma vez e serve as duas partículas, o que dá metade do tráfego da L2 por par;
- cada partícula tem os seus acumuladores, o que dá 2 cadeias de soma independentes na fase 3.

Os temporários passam a 4 arrays (16 KB, alinhados a 16 KB) e continuam a caber na L1. Testámos também 4 partículas por iteração,
mas os 32 registos SVE deixam de chegar (o compilador passa a guardar valores na stack), por isso ficámos com 2.

|                            | Tempo total | Ciclos  | #I      | L1 miss | Loads L1 |
| -------------------------- | ----------- | ------- | ------- | ------- | -------- |
| Antes                      | 0.272 s     | 23.58 G | 36.94 G | 485.8 M | 7.33 G   |
| Tiling em i (2 partículas) | 0.247 s     | 21.13 G | 32.96 G | 245.0 M | 5.25 G   |
| Ganho                      | −9.2 %      | −10.4 % | −10.8 % | −49.6 % | −28 %    |

# r2 > 0 fora do ciclo + reconfirmação do BLK

## Problema encontrado

A fase 2 tinha um `r2 > 0 ? ... : 0` dentro do ciclo vetorizado só para tratar o caso j == i.
Isso custava 5 instruções extra por iteração (30 → 25), em todos os pares.

## Solução proposta

Tirar o teste do ciclo. Depois da fase 2, o termo j == i é posto a zero com 2 `if` escalares por bloco
(`inva[i-j0] = 0`, `invb[ib-j0] = 0`). Não cria nenhuma dependência nova: é uma escrita isolada depois do ciclo.
Depois do tiling, o BLK foi testado de novo e o 512 continua a ser o melhor.

| Versão        | Tempo (s) | Ciclos | Instruções |
| ------------- | --------- | ------ | ---------- |
| tiling U=2    | 0.2470    | 21.13G | 32.96G     |
| r2>0 removido | 0.2396    | 20.62G | 30.46G     |
| Ganho         | −3.0%     | −2.4%  | −7.6%      |

| BLK | 128   | 256   | 384   | 512   | 768   | 1024  |
| --- | ----- | ----- | ----- | ----- | ----- | ----- |
| s   | 0.267 | 0.249 | 0.242 | 0.239 | 0.238 | 0.252 |

O 768 fica igual ao 512, dentro do ruído.

################ 48 threads | ciclo principal = 0.1597 s (201 passos)

Tempos por thread somados nos 201 passos (s).

## VelocityVerlet (região = arranque + trabalho + espera)

| região     | região | arranque | trabalho médio | mín    | máx    | espera |
| ---------- | ------ | -------- | -------------- | ------ | ------ | ------ |
| VV ciclo 1 | 0.0058 | 0.0023   | 0.0003         | 0.0002 | 0.0007 | 0.0031 |
| VV ciclo 2 | 0.0062 | 0.0027   | 0.0005         | 0.0004 | 0.0007 | 0.0031 |

## computeAccelerations: região 0.1446 s (90.6% do ciclo), 2 'omp for'

| parte                   | trabalho médio | mín    | máx    | desequilíbrio (máx/média-1) | espera na barreira (média) | % do ciclo (espera) |
| ----------------------- | -------------- | ------ | ------ | --------------------------- | -------------------------- | ------------------- |
| arranque (fork)         | 0.0024         | 0.0023 | 0.0025 |                             |                            |                     |
| ciclo 1 (forças)        | 0.1205         | 0.1194 | 0.1218 | 1.1%                        | 0.0051                     | 3.2%                |
| ciclo 2 (redução)       | 0.0126         | 0.0121 | 0.0132 | 4.8%                        | 0.0016                     | 1.0%                |
| resto + barreira do fim | 0.0003         |        |        |                             | 0.0022                     | 1.4%                |

| fora das regiões (só a master) | 0.0031 s | 1.9% do ciclo |
| arranque das regiões (fork, todas) | 0.0074 s | 4.6% |
| espera em barreiras (todas) | 0.0152 s | 9.5% |

forças, 5 threads mais lentas: t12 0.1218, t3 0.1215, t40 0.1215, t28 0.1215, t47 0.1215
forças, 5 threads mais rápidas: t23 0.1194, t36 0.1195, t41 0.1195, t45 0.1197, t27 0.1197
forças por grupo de 12 threads (1 CMG com close/cores):
threads 0- 11: trabalho médio 0.1205 s espera média 0.0052 s
threads 12- 23: trabalho médio 0.1206 s espera média 0.0050 s
threads 24- 35: trabalho médio 0.1203 s espera média 0.0053 s
threads 36- 47: trabalho médio 0.1205 s espera média 0.0051 s

### Com codigo vme

média: 0.1686 s
melhor: 0.1641 s
pior: 0.1925 s
mediana: 0.1657 s

sem:

    média:   0.1682 s
    melhor: 0.1641 s
    pior: 0.1914 s
    mediana: 0.1651 s

1. #pragma omp simd reduction(+ : fx, fy, fz) no ciclo j das forças
   falar de array por lane na stack
   Antes: 0.575 s
   Depois: 0.468 s (−19%)

reduction(+ : psum, v2sum) no 2.º ciclo do VelocityVerlet
falar dos mutex

reduction(+ : pot) no computeAccelerations
Antes: 0.297 s
Depois: 0.279 s (−6%)

Antes: 0.279 s
Depois: 0.272 s (−2.5%)
Desequilíbrio das forças: 7.2% → 1.6%

Juntar computeAccelerations + Potential (loop fusion)

| Métrica      | Antes   | Depois  | Variação |
| ------------ | ------- | ------- | -------- |
| Tempo        | 0.468 s | 0.408 s | −12.8%   |
| Instruções   | 36.22 G | 28.46 G | −21%     |
| Ciclos       | 42.52 G | 36.68 G | −14%     |
| Falhas na L1 | 650 M   | 487 M   | −25%     |

aplicar newton
Versão Tempo Ciclos
Antes do Newton (SVE + unroll da fase 2) 0.2259 s 19.70 G
Newton 0.1927 s (−15%) 16.43 G

- cada thread zera o seu array (a redução só lê) 0.1796 s (−6.8%) 15.24 G
- arrays numa struct (sem aliasing na L1/L2) 0.1728 s (−3.8%) 14.64 G
- dynamic,6 + redução em blocos com acumuladores locais 0.1701 s (−1.6%) 14.35 G

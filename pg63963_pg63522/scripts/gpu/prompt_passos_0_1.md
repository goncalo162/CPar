# Prompt: passos 0 e 1 da Fase 2 (CUDA)

Contexto: trabalho de Computação Paralela (UMinho), simulador de dinâmica molecular
(Lennard-Jones, N = 5000, 201 passos de Velocity Verlet, paredes elásticas, sem cutoff,
todos contra todos). A Fase 1 (OpenMP no A64FX, 0,1728 s a 48 threads) está em src/ e é a
referência de correção e de tempo. A Fase 2 é uma versão CUDA para as A100-SXM4-40GB do
Deucalion (partição normal-a100-40, conta f202500010hpcvlabuminhog, `ml CUDA/11.8.0`).

Lê primeiro, em docs/:
- "Notas da A100 e métricas para a Fase 2" (valores do hardware, estimativas, métricas)
- o guião da Fase 2 (molde de cada passo: problema → alteração → validade → resultado → gargalo)

Regras:
- NÃO alteres a versão OpenMP (src/, alvo `md` do Makefile). A versão GPU vive em src_gpu/.
- NÃO reescrevas os scripts que já existem em scripts/gpu/ (run_gpu.sh, job_gpu.sh,
  getMetricas.sh); só os ajustes que forem mesmo precisos, e diz quais.
- Sem data races: cada thread escreve só nos seus próprios elementos, ou usa atómicos/reduções.
- Verifica erros CUDA (macro CK à volta de cada chamada à API, cudaGetLastError depois de
  cada lançamento).

## Passo 0: infraestrutura

1. src_gpu/MD.cu a partir do MD.cpp final da Fase 1: leitura do input, initialize,
   ciclo dos passos e fprintf iguais. Retira o OpenMP desta cópia.
2. N configurável em compilação (-DNPART=5000 por omissão). Troca os arrays estáticos
   [MAXPART] por arrays alocados com N (host) e cudaMalloc (device), uma vez, no início.
3. Makefile (acrescenta, não substituas):
   - `NVFLAGS = -O3 -arch=sm_80` (o job_gpu.sh lê esta linha) e alvo `md_gpu`.
   - `make` gera md e md_gpu; `make run` faz `sbatch scripts/gpu/job_gpu.sh`
     (pede 1 GPU A100, como está no job).
4. O md_gpu imprime no fim, para stderr, exatamente estas linhas (o job vai lê-las):
       tempo_contexto_s=<s>   # cudaFree(0) cronometrado, antes de tudo
       tempo_ciclo_s=<s>      # cudaEvent à volta do ciclo dos 201 passos
       tempo_kernel_forcas_s=<s>  # soma dos tempos do kernel de forças (cudaEvent)
5. Validação: o job_gpu.sh já valida sozinho o cp_average.txt contra compare/reference.csv,
   com a mesma regra de casas decimais do valida_casas.sh. Garante só que o md_gpu escreve
   o cp_average.txt no mesmo formato da Fase 1 (mesmo fprintf) e que compare/ existe no cluster.

## Passo 1: só o kernel de forças na GPU (contraprova, para medir o custo das cópias)

1. Kernel `forcas_ingenuo`: 1 thread por partícula i, ciclo sobre TODOS os j != i
   (N², sem 3.ª lei de Newton). Cada thread escreve só ax[i], ay[i], az[i] e pe_i[i].
   Mesma matemática da Fase 1: uma divisão 1/r² por par e potências em árvore
   (i2, i4, i6 = i4·i2, i8 = i4², s = 2·i2·i4 − 1, f = i8·s, u = i6·(i6 − 1)),
   com o fator 24 fora do ciclo. PE com o fator 1/2, porque cada par conta 2 vezes.
2. Por passo: cudaMemcpy das posições H2D, kernel, cudaMemcpy de ax/ay/az e pe_i D2H,
   soma do PE e VelocityVerlet no CPU, em série. Blocos de 256, grelha ceil(N/256).
3. Estrutura para o passo 2 ser trivial: as cópias por passo e o VelocityVerlet no CPU
   ficam atrás de `#ifdef OFFLOAD_SO_FORCAS` (ligado nesta versão). Os nomes dos kernels
   devem ser estáveis e descritivos (o getMetricas.sh filtra por nome com KERNELS=).

## Entregáveis

- Compila, valida, e corre com `METRICAS=all scripts/gpu/run_gpu.sh --u` (e uma vez com
  `METRICAS="all --picos"`, para termos o pico FP64, o custo de lançamento e o PCIe medidos).
- Uma linha para a tabela da Fase 2:
  versão | tempo do ciclo | tempo de kernel | % memcpy (nsys) | ocupação alcançada |
  GFLOP/s FP64 | IPC | stall principal
- Uma nota de 5 linhas no molde do guião (problema → alteração → validade → resultado →
  gargalo seguinte), com os números medidos.
- Diz se o ncu deu ERR_NVGPUCTRPERM.

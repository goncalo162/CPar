## Regras da Fase 2 (GPU): como trabalhar cada versão

Cada versão nova segue SEMPRE esta ordem, sem saltar passos:

1. **Update** — alterar o código (src_gpu/), só o que a versão pede. Antes de correr, diz-me
   na conversa a hipótese: o que esperas que mude e em quanto (não a escrevas em ficheiro).
2. **Métricas** — correr `METRICAS="all" scripts/gpu/run_gpu.sh --u` (pasta pg63963_pg63522/)
   e esperar pelo fim do job. Se a validação falhar, pára aqui: corrige e volta ao 1.
   Nunca escrevas resultados de um job que não validou.
3. **Escrita de resultados** — só depois de teres os ficheiros do job em
   resultados_gpu/gpu_<JOB>/, acrescenta a versão ao fim de docs/versoes_gpu.md.

Em docs/versoes_gpu.md, cada versão tem SEMPRE este layout e esta informação
(igual à v0, separada da anterior por uma linha "========================================"):

    vN - <nome curto>

    Motivo: o número da versão anterior que motiva esta (com o valor medido).

    Abordagem: o que mudou no código, e só isso. Flags, config (threads por bloco, nº de
    blocos), job(s) usados, nº de corridas.

    Resultados:
    | Versão | Tempo do ciclo | Tempo de kernel | Fora do kernel | Speedup face à anterior | Speedup face à v0 | Speedup face à Fase 1 |
    (a linha da versão anterior e a nova; Fase 1 = 0,1728 s)

    Contadores (ncu): a mesma tabela da v0, com as mesmas linhas e pela mesma ordem —
    FLOPs FP64 por par, GFLOP/s FP64 (ncu e corrida normal, % do pico medido 8302),
    Compute/Memory SOL, ocupação alcançada/teórica, registos por thread, waves por SM,
    IPC por SM, pipe FP64, hit rate L1/L2, intensidade aritmética DRAM/L2, branches
    uniformes, os 3 stalls principais, % de memcpy e nº de cópias/lançamentos por passo (nsys).
    Se uma métrica não se aplicar, escreve "—"; não a tires da tabela.

    3 a 5 bullets: o que os números mostram, cada um com o seu número.

    Validação: PASS/FAIL e o maior desvio nos 201 passos (T, P, KE, PE).

    Conclusão: a hipótese do passo 1 confirmou-se ou não, e porquê; qual é o gargalo
    seguinte e que versão o ataca.

Regras de escrita: valores medidos, nunca estimados, a não ser que digas "estimativa";
vírgula decimal; tempos em s ou µs; sempre o nº do job. Não apagues nem reescrevas versões
anteriores. No fim de cada versão mostra-me o `git diff --stat`; não faças commit.

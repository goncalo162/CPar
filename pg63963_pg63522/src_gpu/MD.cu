/*
    MD.cu - dinâmica molecular de Lennard-Jones, versão CUDA (Fase 2).
    Parte do src/MD.cpp + src/newton.c finais da Fase 1, sem o OpenMP.

    Por omissão os dados vivem na GPU (desde a v2): r e v são copiados uma vez e o passo de
    tempo corre todo em kernels; em cada passo só voltam ao CPU os escalares para o fprintf.
    As forças do passo seguinte correm na GPU enquanto o CPU faz esse fprintf (v5).

    PASSO_V4: passo com 3 kernels e sem essa sobreposição (v2 a v4).
    TEMPOS_KERNEL: mede o kernel de forças com cudaEvents. Atrasa o ciclo, por isso o
    tempo do ciclo mede-se sem esta opção.

    OFFLOAD_SO_FORCAS (v0 e v1): só o cálculo das forças corre na GPU. Em cada passo as
    posições vão para o device e as acelerações e energias voltam; o VelocityVerlet é
    feito no CPU, em série.
*/
#include <stdio.h>
#include <stdlib.h>
#include <math.h>
#include <string.h>
#include <stdbool.h>
#include <time.h>
#include <cuda_runtime.h>

/* Nº de partículas, fixado na compilação: make md_gpu NPART=... */
#ifndef NPART
#define NPART 5000
#endif

/* Threads por bloco do kernel de forças */
#define BLOCO 256

/* KERNEL_V0: forcas_ingenuo, 1 thread por partícula. Sem a flag: forcas_paralelo_j,
   com K_POR_PART threads por partícula. */
#ifdef KERNEL_V0
#undef K_POR_PART
#define K_POR_PART 1
#elif !defined(K_POR_PART)
#define K_POR_PART 16
#endif
/* TILE > 0: forcas_tiles (3.ª lei de Newton, tiles de TILE x TILE). TILE = 0: kernels v0 a v3. */
#ifndef TILE
#define TILE 0
#endif
#if TILE > 0
#ifdef OFFLOAD_SO_FORCAS
#error "forcas_tiles precisa dos dados residentes na GPU (sem OFFLOAD_SO_FORCAS)"
#endif
static_assert(TILE % 32 == 0 && (TILE & (TILE - 1)) == 0, "TILE tem de ser potência de 2, >= 32");
#define WARPS_TILE (TILE / 32)
/* shared por bloco: posições do grupo J + uma cópia das forças em J por warp */
#define TILE_PAD (TILE + 1) /* padding anti bank-conflict nas cópias por warp */
#define SHARED_TILE ((3 * TILE + 3 * WARPS_TILE * TILE_PAD) * sizeof(double))
#endif
/* v5: só com forcas_tiles, que precisa das acelerações a zero */
#if TILE > 0 && !defined(PASSO_V4)
#define PASSO_V5
#endif
static_assert(K_POR_PART > 0 && 32 % K_POR_PART == 0, "K_POR_PART tem de dividir 32 (1 warp)");

/* Aborta com ficheiro e linha se uma chamada à API do CUDA falhar */
#define CK(x)                                                                         \
    do                                                                                \
    {                                                                                 \
        cudaError_t e_ = (x);                                                         \
        if (e_ != cudaSuccess)                                                        \
        {                                                                             \
            fprintf(stderr, "%s:%d: %s\n", __FILE__, __LINE__, cudaGetErrorString(e_)); \
            exit(EXIT_FAILURE);                                                       \
        }                                                                             \
    } while (0)

/* Soma de v^2 de todas as partículas no fim do último VelocityVerlet(); usada pelo
   MeanSquaredVelocity() e pelo Kinetic(). */
static double V2_atual = 0.0;
/* Energia potencial das posições do último computeAccelerations(). */
static double PE_atual = 0.0;

int N;
double sigma = 1.0, epsilon = 1.0, m = 1.0, kB = 1.0;
double NA = 6.022140857e23;
double kBSI = 1.38064852e-23;
double L, Tinit;

/* host: alocados uma vez em alocar() */
double *rx, *ry, *rz;
double *vx, *vy, *vz;
double *ax, *ay, *az;
double *pe_i; /* soma de u(i,j) em j, por partícula */

/* device: alocados uma vez em alocar() */
static double *d_rx, *d_ry, *d_rz;
static double *d_ax, *d_ay, *d_az;
static double *d_pe_i;

#ifndef OFFLOAD_SO_FORCAS
static double *d_vx, *d_vy, *d_vz;

/* Somas de um passo, reduzidas na GPU */
struct Escalares
{
    double pe;   /* soma dos pe_i (cada par conta 2 vezes) */
    double psum; /* momento trocado com as paredes, a dividir por dt */
    double v2;   /* soma de v^2 */
};
static Escalares *d_soma;
#endif

#ifdef PASSO_V5
static Escalares *h_soma;       /* pinned: a cópia assíncrona precisa disso */
static cudaEvent_t ev_copiado;  /* a cópia dos escalares do passo acabou */
static bool ultimo_passo = false;
#endif

static cudaEvent_t ev_ciclo0, ev_ciclo1;
#ifdef TEMPOS_KERNEL
/* cudaEvents e tempo acumulado do kernel de forças. Dois pares, usados à vez: na v5 as
   forças do passo seguinte são lançadas antes de se ler o tempo das do passo atual. */
static cudaEvent_t ev_forcas[2][2];
static int par_forcas = 0; /* par do último lançamento */
static double t_forcas_ms = 0.0;

/* O kernel desse par já tem de ter acabado */
static void soma_tempo_forcas(int par)
{
    float ms;
    CK(cudaEventElapsedTime(&ms, ev_forcas[par][0], ev_forcas[par][1]));
    t_forcas_ms += ms;
}
#endif

char atype[10];

void alocar(void);
void libertar(void);
void copiar_para_gpu(void);
void computeAccelerations(void);
double Potential(void);
void initialize(void);
double VelocityVerlet(double dt, int iter, FILE *fp);
double gaussdist(void);
void initializeVelocities(void);
double MeanSquaredVelocity(void);
double Kinetic(void);

#ifdef KERNEL_V0
/* Forças e energia por força bruta: a thread i soma as contribuições de todos os j != i.
   N^2 interações, sem a 3.ª lei de Newton: cada thread só escreve nos elementos i, por
   isso não há data races. Mesma matemática do src/newton.c. */
__global__ void forcas_ingenuo(int n,
                               const double *__restrict__ x, const double *__restrict__ y,
                               const double *__restrict__ z,
                               double *__restrict__ fx, double *__restrict__ fy,
                               double *__restrict__ fz, double *__restrict__ pe)
{
    const int i = blockIdx.x * blockDim.x + threadIdx.x;
    if (i >= n) /* o último bloco não fica cheio */
        return;

    const double xi = x[i], yi = y[i], zi = z[i];
    double sx = 0.0, sy = 0.0, sz = 0.0, su = 0.0;

    for (int j = 0; j < n; j++)
    {
        if (j == i)
            continue;

        const double dx = xi - x[j], dy = yi - y[j], dz = zi - z[j];
        const double r2 = dx * dx + dy * dy + dz * dz;

        const double i2 = 1.0 / r2; /* a única divisão do par */
        const double i4 = i2 * i2, i6 = i4 * i2, i8 = i4 * i4;
        const double f = i8 * ((i2 + i2) * i4 - 1.0);

        sx += dx * f;
        sy += dy * f;
        sz += dz * f;
        su += i6 * (i6 - 1.0);
    }

    fx[i] = 24.0 * sx;
    fy[i] = 24.0 * sy;
    fz[i] = 24.0 * sz;
    pe[i] = su;
}
#else
/* 1/x: estimativa da GPU (erro relativo ~1e-6) e um passo de Newton cúbico, que chega à
   precisão do double (erro medido: 1,1e-16). Ao contrário de 1.0/x, não tem o teste nem o
   salto para os casos especiais (0, inf, subnormais), que aqui não ocorrem.
   DIV_IEEE: volta à divisão 1.0/x da v1 e da v2. */
__device__ __forceinline__ double inverso(double x)
{
#ifdef DIV_IEEE
    return 1.0 / x;
#else
    double y;
    asm("rcp.approx.ftz.f64 %0, %1;" : "=d"(y) : "d"(x));
    const double e = fma(-x, y, 1.0);
#ifdef NEWTON_QUAD
    return fma(y, e, y); /* um passo de Newton: y*(1+e) */
#else
    return fma(y, fma(e, e, e), y);
#endif
#endif
}

/* Soma v nas K_POR_PART threads do grupo; o total fica na lane 0 do grupo. */
__device__ __forceinline__ double soma_grupo(double v)
{
    for (int off = K_POR_PART / 2; off > 0; off /= 2)
        v += __shfl_down_sync(0xffffffff, v, off, K_POR_PART);
    return v;
}

/* Como o forcas_ingenuo, mas com K_POR_PART threads por partícula: a lane l do grupo faz
   j = l, l + K, l + 2K, ... (lanes seguidas lêem j seguidos: acessos coalescidos).
   Só a lane 0 de cada grupo escreve o elemento i, por isso não há data races. */
__global__ void forcas_paralelo_j(int n,
                                  const double *__restrict__ x, const double *__restrict__ y,
                                  const double *__restrict__ z,
                                  double *__restrict__ fx, double *__restrict__ fy,
                                  double *__restrict__ fz, double *__restrict__ pe)
{
    const int i = (blockIdx.x * blockDim.x + threadIdx.x) / K_POR_PART;
    const int lane = threadIdx.x % K_POR_PART;
    double sx = 0.0, sy = 0.0, sz = 0.0, su = 0.0;

    /* As threads com i >= n (último bloco) não podem sair já: o shuffle usa a máscara
       cheia e espera pelas 32 do warp. Seguem com as somas a zero. */
    if (i < n)
    {
        const double xi = x[i], yi = y[i], zi = z[i];

        for (int j = lane; j < n; j += K_POR_PART)
        {
            if (j == i)
                continue;

            const double dx = xi - x[j], dy = yi - y[j], dz = zi - z[j];
            const double r2 = dx * dx + dy * dy + dz * dz;

            const double i2 = inverso(r2); /* a única divisão do par */
            const double i4 = i2 * i2, i6 = i4 * i2, i12 = i6 * i6;
#ifdef S_I4
            const double i8 = i4 * i4;
            const double f = i8 * ((i2 + i2) * i4 - 1.0); /* v1 e v2, como na Fase 1 */
            su += i6 * (i6 - 1.0);
#else
            /* f = i8*(2*i6 - 1) = (2*i12 - i6)*i2 = (i12 + (i12 - i6))*i2.
               su = i12 - i6 = i6*(i6-1), reutilizado no cálculo de f: 6 ops em vez de 8 */
            const double su_par = i12 - i6;
            const double f = (i12 + su_par) * i2;
            su += su_par;
#endif

            sx += dx * f;
            sy += dy * f;
            sz += dz * f;
        }
    }

    sx = soma_grupo(sx);
    sy = soma_grupo(sy);
    sz = soma_grupo(sz);
    su = soma_grupo(su);

    if (lane == 0 && i < n)
    {
        fx[i] = 24.0 * sx;
        fy[i] = 24.0 * sy;
        fz[i] = 24.0 * sz;
        pe[i] = su;
    }
}
#endif

#if TILE > 0
/* 3.ª lei de Newton por tiles: as partículas dividem-se em grupos de TILE e cada bloco trata
   um par de grupos (I, J) com I <= J. A thread t fica com a partícula t do grupo I, soma +f
   em registos e -f em shared, na partícula do grupo J.

   Porque não há data races:
   - cada warp soma as forças em J na sua própria cópia, por isso 2 warps nunca escrevem na
     mesma posição;
   - dentro do warp, no passo s a lane l usa j = (l + s) % TILE: 32 lanes, 32 valores de j
     diferentes. O __syncwarp() no fim de cada passo garante que a escrita de uma lane está
     feita antes de outra lane pegar no mesmo j no passo seguinte;
   - as cópias só se juntam depois do __syncthreads(), e aí a thread t só mexe na coluna t;
   - entre blocos (o mesmo grupo aparece em vários tiles) as somas globais são atómicas. */
__global__ void forcas_tiles(int n,
                             const double *__restrict__ x, const double *__restrict__ y,
                             const double *__restrict__ z,
                             double *fx, double *fy, double *fz, double *pe)
{
    extern __shared__ double sh[];
    double *const xj = sh, *const yj = sh + TILE, *const zj = sh + 2 * TILE;
    double *const copias = sh + 3 * TILE; /* [warp][componente][j] */

    const int t = threadIdx.x, lane = t % 32;
    double *const gx = copias + 3 * TILE_PAD * (t / 32), *const gy = gx + TILE_PAD, *const gz = gy + TILE_PAD;

    /* blockIdx.x -> (I, J): o triângulo I <= J dobrado num retângulo com nt|1 colunas */
    const int nt = (n + TILE - 1) / TILE;
    const int colunas = nt | 1, d = colunas - nt;
    const int lin = blockIdx.x / colunas, col = blockIdx.x % colunas;
    const int I = (col >= lin + d) ? lin : nt - lin - d;
    const int J = (col >= lin + d) ? col - d : nt - 1 - col;

    const int i = I * TILE + t, gj = J * TILE + t;
    const bool tem_i = i < n, tem_j = gj < n; /* o último grupo pode não estar cheio */

    xj[t] = tem_j ? x[gj] : 0.0;
    yj[t] = tem_j ? y[gj] : 0.0;
    zj[t] = tem_j ? z[gj] : 0.0;
    for (int k = 0; k < 3 * WARPS_TILE; k++)
        copias[k * TILE_PAD + t] = 0.0;
    __syncthreads();

    const double xi = tem_i ? x[i] : 0.0, yi = tem_i ? y[i] : 0.0, zi = tem_i ? z[i] : 0.0;
    double sx = 0.0, sy = 0.0, sz = 0.0, su = 0.0;

    /* j válidos: na diagonal só j > i, para contar cada par uma vez */
    const int jmin = (I == J) ? t + 1 : 0;
    const int jmax = !tem_i ? 0 : min(TILE, n - J * TILE);

    for (int s = 0; s < TILE; s++)
    {
        const int j = (lane + s) & (TILE - 1);
        if (j >= jmin && j < jmax)
        {
            const double dx = xi - xj[j], dy = yi - yj[j], dz = zi - zj[j];
            const double r2 = dx * dx + dy * dy + dz * dz;

            const double i2 = inverso(r2);
            const double i4 = i2 * i2, i6 = i4 * i2, i12 = i6 * i6;
            /* f = i8*(2*i6-1) = (2*i12 - i6)*i2 = (i12 + su_par)*i2; su_par = i12 - i6 = i6*(i6-1) */
            const double su_par = i12 - i6;
            const double f = (i12 + su_par) * i2;

            sx += dx * f;
            sy += dy * f;
            sz += dz * f;
            su += su_par;

            gx[j] -= dx * f;
            gy[j] -= dy * f;
            gz[j] -= dz * f;
        }
        __syncwarp();
    }
    __syncthreads();

    /* junta as cópias dos warps, em árvore, na cópia 0 (cada thread na sua coluna) */
    for (int passo = 1; passo < WARPS_TILE; passo *= 2)
        for (int w = 0; w + passo < WARPS_TILE; w += 2 * passo)
            for (int c = 0; c < 3; c++)
                copias[(3 * w + c) * TILE_PAD + t] += copias[(3 * (w + passo) + c) * TILE_PAD + t];

    if (tem_j)
    {
        atomicAdd(&fx[gj], 24.0 * copias[t]);
        atomicAdd(&fy[gj], 24.0 * copias[TILE_PAD + t]);
        atomicAdd(&fz[gj], 24.0 * copias[2 * TILE_PAD + t]);
    }
    if (tem_i)
    {
        atomicAdd(&fx[i], 24.0 * sx);
        atomicAdd(&fy[i], 24.0 * sy);
        atomicAdd(&fz[i], 24.0 * sz);
        atomicAdd(&pe[i], su); /* cada par conta uma só vez */
    }
}
#endif

#ifndef OFFLOAD_SO_FORCAS
/* Primeira metade do passo: posições + primeira metade das velocidades. */
__global__ void verlet_parte1(int n, double dt, double half_dt, double half_dt2,
                              double *__restrict__ x, double *__restrict__ y, double *__restrict__ z,
                              double *__restrict__ vx, double *__restrict__ vy, double *__restrict__ vz,
                              const double *__restrict__ ax, const double *__restrict__ ay,
                              const double *__restrict__ az)
{
    const int i = blockIdx.x * blockDim.x + threadIdx.x;
    if (i >= n)
        return;

    x[i] += vx[i] * dt + ax[i] * half_dt2;
    y[i] += vy[i] * dt + ay[i] * half_dt2;
    z[i] += vz[i] * dt + az[i] * half_dt2;

    vx[i] += ax[i] * half_dt;
    vy[i] += ay[i] * half_dt;
    vz[i] += az[i] * half_dt;
}

/* Parede elástica numa direção: inverte v se a partícula saiu da caixa e devolve o
   momento trocado (a dividir por dt). */
__device__ __forceinline__ double parede(double x, double *v, double lado, double dois_m_dt)
{
    if (x < 0.0 || x >= lado)
    {
        *v = -*v;
        return dois_m_dt * fabs(*v);
    }
    return 0.0;
}

__device__ __forceinline__ double soma_warp(double v)
{
    for (int off = 16; off > 0; off /= 2)
        v += __shfl_down_sync(0xffffffff, v, off);
    return v;
}

/* Junta as somas de um bloco: no warp (shuffle), depois no bloco (shared) e só então na
   struct global, com 3 atómicos por bloco. Chamada por todas as threads do bloco. */
__device__ __forceinline__ void reduz_bloco(double pe, double ps, double v2, Escalares *soma)
{
    __shared__ double parcial[3][BLOCO / 32];

    pe = soma_warp(pe);
    ps = soma_warp(ps);
    v2 = soma_warp(v2);

    if (threadIdx.x % 32 == 0)
    {
        const int w = threadIdx.x / 32;
        parcial[0][w] = pe;
        parcial[1][w] = ps;
        parcial[2][w] = v2;
    }
    __syncthreads();

    if (threadIdx.x == 0)
    {
        for (int w = 1; w < BLOCO / 32; w++)
        {
            pe += parcial[0][w];
            ps += parcial[1][w];
            v2 += parcial[2][w];
        }
        atomicAdd(&soma->pe, pe);
        atomicAdd(&soma->psum, ps);
        atomicAdd(&soma->v2, v2);
    }
}

/* Segunda metade: resto das velocidades, paredes elásticas e somas (PE, psum, v^2).
   Cada thread só escreve a velocidade da sua partícula. */
__global__ void verlet_parte2(int n, double half_dt, double lado, double dois_m_dt,
                              const double *__restrict__ x, const double *__restrict__ y,
                              const double *__restrict__ z,
                              double *__restrict__ vx, double *__restrict__ vy, double *__restrict__ vz,
                              const double *__restrict__ ax, const double *__restrict__ ay,
                              const double *__restrict__ az,
                              const double *__restrict__ pe_i, Escalares *soma)
{
    const int i = blockIdx.x * blockDim.x + threadIdx.x;
    double pe = 0.0, ps = 0.0, v2 = 0.0;

    /* i >= n: segue com zeros, porque o shuffle e a barreira precisam de todas as threads */
    if (i < n)
    {
        double ux = vx[i] + ax[i] * half_dt;
        double uy = vy[i] + ay[i] * half_dt;
        double uz = vz[i] + az[i] * half_dt;

        ps += parede(x[i], &ux, lado, dois_m_dt);
        ps += parede(y[i], &uy, lado, dois_m_dt);
        ps += parede(z[i], &uz, lado, dois_m_dt);

        vx[i] = ux;
        vy[i] = uy;
        vz[i] = uz;
        v2 = ux * ux + uy * uy + uz * uz;
        pe = pe_i[i];
    }

    reduz_bloco(pe, ps, v2, soma);
}

#ifdef PASSO_V5
/* Segunda metade deste passo e, se houver outro (seguinte), a primeira metade do próximo:
   posições, meia velocidade e acelerações a zero, prontas para os atómicos do forcas_tiles.
   Cada thread só mexe na sua partícula; as somas são as do passo atual. */
__global__ void verlet_junto(int n, bool seguinte, double dt, double half_dt, double half_dt2,
                             double lado, double dois_m_dt,
                             double *__restrict__ x, double *__restrict__ y, double *__restrict__ z,
                             double *__restrict__ vx, double *__restrict__ vy, double *__restrict__ vz,
                             double *__restrict__ ax, double *__restrict__ ay, double *__restrict__ az,
                             double *__restrict__ pe_i, Escalares *soma)
{
    const int i = blockIdx.x * blockDim.x + threadIdx.x;
    double pe = 0.0, ps = 0.0, v2 = 0.0;

    if (i < n)
    {
        const double axi = ax[i], ayi = ay[i], azi = az[i];
        double xi = x[i], yi = y[i], zi = z[i];
        double ux = vx[i] + axi * half_dt;
        double uy = vy[i] + ayi * half_dt;
        double uz = vz[i] + azi * half_dt;

        ps += parede(xi, &ux, lado, dois_m_dt);
        ps += parede(yi, &uy, lado, dois_m_dt);
        ps += parede(zi, &uz, lado, dois_m_dt);

        v2 = ux * ux + uy * uy + uz * uz;
        pe = pe_i[i];

        if (seguinte)
        {
            xi += ux * dt + axi * half_dt2;
            yi += uy * dt + ayi * half_dt2;
            zi += uz * dt + azi * half_dt2;
            x[i] = xi;
            y[i] = yi;
            z[i] = zi;

            ux += axi * half_dt;
            uy += ayi * half_dt;
            uz += azi * half_dt;

            ax[i] = ay[i] = az[i] = pe_i[i] = 0.0;
        }
        vx[i] = ux;
        vy[i] = uy;
        vz[i] = uz;
    }

    reduz_bloco(pe, ps, v2, soma);
}
#endif
#endif

static double agora(void)
{
    struct timespec t;
    clock_gettime(CLOCK_MONOTONIC, &t);
    return t.tv_sec + 1e-9 * t.tv_nsec;
}

int main(void)
{
    /* O arranque do contexto CUDA é um custo fixo: mede-se à parte, antes de tudo. */
    const double t0_ctx = agora();
    CK(cudaFree(0));
    const double tempo_contexto = agora() - t0_ctx;

    int i;
    double dt, Vol, Temp, Press, Pavg, Tavg, rho;
    double VolFac, TempFac, PressFac, timefac;
    double KE, PE, mvs, gc, Z;
    char prefix[1000], tfn[1100], ofn[1100], afn[1100];
    FILE *tfp, *ofp, *afp;

    printf("\n  !!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!\n");
    printf("                  WELCOME TO WILLY P CHEM MD!\n");
    printf("  !!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!\n");
    printf("\n  ENTER A TITLE FOR YOUR CALCULATION!\n");
    if (scanf("%999s", prefix) != 1)
        return EXIT_FAILURE;

    snprintf(tfn, sizeof tfn, "%s_traj.xyz", prefix);
    snprintf(ofn, sizeof ofn, "%s_output.txt", prefix);
    snprintf(afn, sizeof afn, "%s_average.txt", prefix);

    printf("\n  WHICH NOBLE GAS WOULD YOU LIKE TO SIMULATE? (DEFAULT IS ARGON)\n");
    printf("  Type He, Ne, Ar, Kr, or Xe:\n");
    if (scanf("%9s", atype) != 1)
        return EXIT_FAILURE;

    if (strcmp(atype, "He") == 0)
    {
        VolFac = 1.8399744000000005e-29;
        PressFac = 8152287.336171632;
        TempFac = 10.864459551225972;
        timefac = 1.7572698825166272e-12;
    }
    else if (strcmp(atype, "Ne") == 0)
    {
        VolFac = 2.0570823999999997e-29;
        PressFac = 27223022.27659913;
        TempFac = 40.560648991243625;
        timefac = 2.1192341945685407e-12;
    }
    else if (strcmp(atype, "Ar") == 0)
    {
        VolFac = 3.7949992920124995e-29;
        PressFac = 51695201.06691862;
        TempFac = 142.095;
        timefac = 2.09618e-12;
    }
    else if (strcmp(atype, "Kr") == 0)
    {
        VolFac = 4.5882712000000004e-29;
        PressFac = 59935428.40275003;
        TempFac = 199.1817584391428;
        timefac = 8.051563913585078e-13;
    }
    else if (strcmp(atype, "Xe") == 0)
    {
        VolFac = 5.4872e-29;
        PressFac = 70527773.72794868;
        TempFac = 280.30305642163006;
        timefac = 9.018957925790732e-13;
    }
    else
    {
        strcpy(atype, "Ar");
        VolFac = 3.7949992920124995e-29;
        PressFac = 51695201.06691862;
        TempFac = 142.095;
        timefac = 2.09618e-12;
    }

    printf("\n  YOU ARE SIMULATING %s GAS!\n", atype);
    printf("\n  ENTER THE INITIAL TEMPERATURE IN KELVIN:\n");
    if (scanf("%lf", &Tinit) != 1 || Tinit < 0.0)
    {
        fprintf(stderr, "Temperature must be a non-negative number.\n");
        return EXIT_FAILURE;
    }
    Tinit /= TempFac;

    printf("\n  ENTER THE NUMBER DENSITY IN moles/m^3:\n");
    if (scanf("%lf", &rho) != 1 || rho <= 0.0)
    {
        fprintf(stderr, "Density must be positive.\n");
        return EXIT_FAILURE;
    }

    N = NPART;
    Vol = N / (rho * NA);
    Vol /= VolFac;

    if (Vol < N)
    {
        fprintf(stderr, "Density too high: available volume is too small.\n");
        return EXIT_FAILURE;
    }

    L = cbrt(Vol);

    tfp = fopen(tfn, "w");
    ofp = fopen(ofn, "w");
    afp = fopen(afn, "w");
    if (!tfp || !ofp || !afp)
    {
        perror("Could not open output file");
        if (tfp)
            fclose(tfp);
        if (ofp)
            fclose(ofp);
        if (afp)
            fclose(afp);
        return EXIT_FAILURE;
    }

    int NumTime;
    if (strcmp(atype, "He") == 0)
    {
        dt = 0.2e-14 / timefac;
        NumTime = 50000;
    }
    else
    {
        dt = 0.5e-14 / timefac;
        NumTime = 200;
    }
    alocar();
    initialize();
#ifndef OFFLOAD_SO_FORCAS
    copiar_para_gpu();
#endif
    computeAccelerations();
#if defined(TEMPOS_KERNEL) && defined(OFFLOAD_SO_FORCAS)
    t_forcas_ms = 0.0; /* tempo_kernel_forcas_s só conta os lançamentos do ciclo */
#endif

    fprintf(tfp, "%d\n", N);
    Pavg = 0.0;
    Tavg = 0.0;

    int tenp = NumTime / 10;
    fprintf(ofp, "time (s) T(t) (K) P(t) (Pa) Kinetic En. (n.u.) Potential En. (n.u.) Total En. (n.u.)\n");
    printf("PERCENTAGE OF CALCULATION COMPLETE:\n[");

    CK(cudaEventRecord(ev_ciclo0));
    for (i = 0; i < NumTime + 1; i++)
    {
        if (tenp > 0 && i > 0 && i % tenp == 0)
        {
            int percent = (int)(100.0 * i / NumTime);
            if (percent > 100)
                percent = 100;
            printf(" %d%% |", percent);
            fflush(stdout);
        }

#ifdef PASSO_V5
        ultimo_passo = (i == NumTime);
#endif
        Press = VelocityVerlet(dt, i + 1, tfp) * PressFac;
        mvs = MeanSquaredVelocity();
        KE = Kinetic();
        PE = Potential();

        Temp = m * mvs / (3.0 * kB) * TempFac;
        if (Temp != 0.0)
        {
            gc = NA * Press * (Vol * VolFac) / (N * Temp);
            Z = Press * (Vol * VolFac) / (N * kBSI * Temp);
        }
        else
        {
            gc = 0.0;
            Z = 0.0;
        }

        Tavg += Temp;
        Pavg += Press;

        fprintf(ofp, "%8.4e %20.8f %20.8f %20.8f %20.8f %20.8f\n",
                i * dt * timefac, Temp, Press, KE, PE, KE + PE);
    }
    CK(cudaEventRecord(ev_ciclo1));
    CK(cudaEventSynchronize(ev_ciclo1));
    float ciclo_ms;
    CK(cudaEventElapsedTime(&ciclo_ms, ev_ciclo0, ev_ciclo1));

    Pavg /= NumTime;
    Tavg /= NumTime;
    Z = Pavg * (Vol * VolFac) / (N * kBSI * Tavg);
    gc = NA * Pavg * (Vol * VolFac) / (N * Tavg);

    fprintf(afp, "Total Time (s) T (K) P (Pa) PV/nT (J/(mol K)) Z V (m^3) N\n");
    fprintf(afp, "%8.4e %15.5f %15.5f %10.5f %10.5f %10.5e %d\n",
            (NumTime + 1) * dt * timefac, Tavg, Pavg, gc, Z, Vol * VolFac, N);

    printf("\nSimulation complete.\nTrajectory: %s\nOutput: %s\nAverages: %s\n", tfn, ofn, afn);
    printf("Average temperature (K): %.5f\nAverage pressure (Pa): %.5f\n", Tavg, Pavg);
    printf("PV/nT (J mol^-1 K^-1): %.5f\nCompressibility: %.5f\n", gc, Z);
    printf("Percent error in gas constant: %.5f%%\n",
           100.0 * fabs(gc - 8.3144598) / 8.3144598);

    fclose(tfp);
    fclose(ofp);
    fclose(afp);
    libertar();

    /* O job junta stdout e stderr no mesmo ficheiro: sem o fflush estas linhas
       apareciam no meio do texto que ainda está no buffer do stdout. */
    fflush(stdout);
    fprintf(stderr, "tempo_contexto_s=%.6f\n", tempo_contexto);
    fprintf(stderr, "tempo_ciclo_s=%.6f\n", ciclo_ms * 1e-3);
#ifdef TEMPOS_KERNEL
    fprintf(stderr, "tempo_kernel_forcas_s=%.6f\n", t_forcas_ms * 1e-3);
#endif
    return EXIT_SUCCESS;
}

static double *aloca_host(void)
{
    double *p = (double *)malloc(N * sizeof(double));
    if (!p)
    {
        perror("malloc");
        exit(EXIT_FAILURE);
    }
    return p;
}

void alocar(void)
{
    double **host[] = {&rx, &ry, &rz, &vx, &vy, &vz, &ax, &ay, &az, &pe_i};
#if TILE == 0
    double **device[] = {&d_rx, &d_ry, &d_rz, &d_ax, &d_ay, &d_az, &d_pe_i};
#endif

    for (double **p : host)
        *p = aloca_host();
#if TILE > 0
    /* acelerações e pe_i seguidos: zeram-se com um só memset por passo */
    CK(cudaMalloc(&d_ax, 4 * N * sizeof(double)));
    d_ay = d_ax + N;
    d_az = d_ax + 2 * N;
    d_pe_i = d_ax + 3 * N;
    for (double **p : {&d_rx, &d_ry, &d_rz})
        CK(cudaMalloc(p, N * sizeof(double)));
    /* acima dos 48 KiB por omissão (TILE = 256) é preciso pedir */
    CK(cudaFuncSetAttribute(forcas_tiles, cudaFuncAttributeMaxDynamicSharedMemorySize, SHARED_TILE));
#else
    for (double **p : device)
        CK(cudaMalloc(p, N * sizeof(double)));
#endif

#ifndef OFFLOAD_SO_FORCAS
    CK(cudaMalloc(&d_vx, N * sizeof(double)));
    CK(cudaMalloc(&d_vy, N * sizeof(double)));
    CK(cudaMalloc(&d_vz, N * sizeof(double)));
    CK(cudaMalloc(&d_soma, sizeof(Escalares)));
#endif

    CK(cudaEventCreate(&ev_ciclo0));
    CK(cudaEventCreate(&ev_ciclo1));
#ifdef TEMPOS_KERNEL
    for (auto &par : ev_forcas)
        for (cudaEvent_t &e : par)
            CK(cudaEventCreate(&e));
#endif
#ifdef PASSO_V5
    CK(cudaMallocHost(&h_soma, sizeof(Escalares)));
    CK(cudaEventCreateWithFlags(&ev_copiado, cudaEventDisableTiming));
#endif
}

void libertar(void)
{
    double *host[] = {rx, ry, rz, vx, vy, vz, ax, ay, az, pe_i};
#if TILE > 0
    double *device[] = {d_rx, d_ry, d_rz, d_ax}; /* d_ax inclui d_ay, d_az e d_pe_i */
#else
    double *device[] = {d_rx, d_ry, d_rz, d_ax, d_ay, d_az, d_pe_i};
#endif

    for (double *p : host)
        free(p);
    for (double *p : device)
        CK(cudaFree(p));

#ifndef OFFLOAD_SO_FORCAS
    CK(cudaFree(d_vx));
    CK(cudaFree(d_vy));
    CK(cudaFree(d_vz));
    CK(cudaFree(d_soma));
#endif

    CK(cudaEventDestroy(ev_ciclo0));
    CK(cudaEventDestroy(ev_ciclo1));
#ifdef TEMPOS_KERNEL
    for (auto &par : ev_forcas)
        for (cudaEvent_t &e : par)
            CK(cudaEventDestroy(e));
#endif
#ifdef PASSO_V5
    CK(cudaFreeHost(h_soma));
    CK(cudaEventDestroy(ev_copiado));
#endif
}

#ifndef OFFLOAD_SO_FORCAS
/* Uma vez, depois do initialize(). As acelerações já nascem na GPU, no primeiro
   computeAccelerations(). */
void copiar_para_gpu(void)
{
    const size_t bytes = N * sizeof(double);

    CK(cudaMemcpy(d_rx, rx, bytes, cudaMemcpyHostToDevice));
    CK(cudaMemcpy(d_ry, ry, bytes, cudaMemcpyHostToDevice));
    CK(cudaMemcpy(d_rz, rz, bytes, cudaMemcpyHostToDevice));
    CK(cudaMemcpy(d_vx, vx, bytes, cudaMemcpyHostToDevice));
    CK(cudaMemcpy(d_vy, vy, bytes, cudaMemcpyHostToDevice));
    CK(cudaMemcpy(d_vz, vz, bytes, cudaMemcpyHostToDevice));
}
#endif

/* Lança o kernel de forças. O forcas_tiles soma com atómicos: d_ax (que inclui d_ay, d_az e
   d_pe_i) já tem de estar a zero. */
static void lanca_forcas(void)
{
#if TILE > 0
    const int grupos = (N + TILE - 1) / TILE;
    const int blocos = grupos * (grupos + 1) / 2;
#else
    const int blocos = (N * K_POR_PART + BLOCO - 1) / BLOCO;
#endif
#ifdef TEMPOS_KERNEL
    par_forcas ^= 1;
    CK(cudaEventRecord(ev_forcas[par_forcas][0]));
#endif
#if TILE > 0
    forcas_tiles<<<blocos, TILE, SHARED_TILE>>>(N, d_rx, d_ry, d_rz, d_ax, d_ay, d_az, d_pe_i);
#elif defined(KERNEL_V0)
    forcas_ingenuo<<<blocos, BLOCO>>>(N, d_rx, d_ry, d_rz, d_ax, d_ay, d_az, d_pe_i);
#else
    forcas_paralelo_j<<<blocos, BLOCO>>>(N, d_rx, d_ry, d_rz, d_ax, d_ay, d_az, d_pe_i);
#endif
    CK(cudaGetLastError());
#ifdef TEMPOS_KERNEL
    CK(cudaEventRecord(ev_forcas[par_forcas][1]));
#endif
}

/* Acelerações e energia potencial das posições atuais. Desde a v2 só lança o kernel. */
void computeAccelerations(void)
{
#ifdef OFFLOAD_SO_FORCAS
    const size_t bytes = N * sizeof(double);

    CK(cudaMemcpy(d_rx, rx, bytes, cudaMemcpyHostToDevice));
    CK(cudaMemcpy(d_ry, ry, bytes, cudaMemcpyHostToDevice));
    CK(cudaMemcpy(d_rz, rz, bytes, cudaMemcpyHostToDevice));
#endif

#if TILE > 0
    CK(cudaMemsetAsync(d_ax, 0, 4 * N * sizeof(double)));
#endif
    lanca_forcas();

#ifdef OFFLOAD_SO_FORCAS
    CK(cudaMemcpy(ax, d_ax, bytes, cudaMemcpyDeviceToHost)); /* espera pelo kernel */
    CK(cudaMemcpy(ay, d_ay, bytes, cudaMemcpyDeviceToHost));
    CK(cudaMemcpy(az, d_az, bytes, cudaMemcpyDeviceToHost));
    CK(cudaMemcpy(pe_i, d_pe_i, bytes, cudaMemcpyDeviceToHost));

    double pot = 0.0;
    for (int i = 0; i < N; i++)
        pot += pe_i[i];
    /* Na Fase 1: PE = 8 * epsilon * (soma com cada par contado uma vez).
       Aqui cada par conta 2 vezes, daí o 1/2. */
    PE_atual = 8.0 * epsilon * 0.5 * pot;

#ifdef TEMPOS_KERNEL
    CK(cudaEventSynchronize(ev_forcas[par_forcas][1]));
    soma_tempo_forcas(par_forcas);
#endif
#endif
}

double Potential(void)
{
    return PE_atual;
}

void initialize(void)
{
    int n = (int)ceil(cbrt((double)N));
    double pos = L / n;
    int p = 0;

    for (int i = 0; i < n; i++)
    {
        for (int j = 0; j < n; j++)
        {
            for (int k = 0; k < n; k++)
            {
                if (p < N)
                {
                    rx[p] = (i + 0.5) * pos;
                    ry[p] = (j + 0.5) * pos;
                    rz[p] = (k + 0.5) * pos;
                }
                p++;
            }
        }
    }
    initializeVelocities();
}

double MeanSquaredVelocity(void)
{
    return V2_atual / N;
}

double Kinetic(void)
{
    return 0.5 * m * V2_atual;
}

#ifdef OFFLOAD_SO_FORCAS
/* Integração no CPU, em série */
double VelocityVerlet(double dt, int iter, FILE *fp)
{
    (void)iter;
    (void)fp;

    double psum = 0.0, v2sum = 0.0;
    const double half_dt = 0.5 * dt;
    const double half_dt2 = 0.5 * dt * dt;

    // Primeira metade do passo: posições + primeira metade das velocidades.
    for (int i = 0; i < N; i++)
    {
        rx[i] += vx[i] * dt + ax[i] * half_dt2;
        ry[i] += vy[i] * dt + ay[i] * half_dt2;
        rz[i] += vz[i] * dt + az[i] * half_dt2;

        vx[i] += ax[i] * half_dt;
        vy[i] += ay[i] * half_dt;
        vz[i] += az[i] * half_dt;
    }

    computeAccelerations();

    // Segunda metade: resto das velocidades, paredes elásticas e somas.
    for (int i = 0; i < N; i++)
    {
        vx[i] += ax[i] * half_dt;
        vy[i] += ay[i] * half_dt;
        vz[i] += az[i] * half_dt;

        if (rx[i] < 0.0)
        {
            vx[i] = -vx[i];
            psum += 2.0 * m * fabs(vx[i]) / dt;
        }
        else if (rx[i] >= L)
        {
            vx[i] = -vx[i];
            psum += 2.0 * m * fabs(vx[i]) / dt;
        }

        if (ry[i] < 0.0)
        {
            vy[i] = -vy[i];
            psum += 2.0 * m * fabs(vy[i]) / dt;
        }
        else if (ry[i] >= L)
        {
            vy[i] = -vy[i];
            psum += 2.0 * m * fabs(vy[i]) / dt;
        }

        if (rz[i] < 0.0)
        {
            vz[i] = -vz[i];
            psum += 2.0 * m * fabs(vz[i]) / dt;
        }
        else if (rz[i] >= L)
        {
            vz[i] = -vz[i];
            psum += 2.0 * m * fabs(vz[i]) / dt;
        }

        v2sum += vx[i] * vx[i] + vy[i] * vy[i] + vz[i] * vz[i];
    }

    V2_atual = v2sum;
    return psum / (6.0 * L * L);
}
#elif defined(PASSO_V5)
/* Passo inteiro na GPU, com 2 kernels, e as forças do passo seguinte sobrepostas ao fprintf.
   À entrada, a stream já tem (ou já acabou) as forças deste passo, exceto no primeiro.

   Porque não há corrida entre o CPU e a GPU:
   - o CPU só lê h_soma depois do cudaEventSynchronize(ev_copiado), ou seja, com a cópia feita;
   - a GPU só volta a escrever em h_soma na cópia do passo seguinte, que só é lançada na
     próxima chamada, já depois do fprintf. O forcas_tiles não toca em h_soma nem em d_soma;
   - na GPU tudo corre na mesma stream, pela ordem de lançamento. */
double VelocityVerlet(double dt, int iter, FILE *fp)
{
    (void)fp;

    const double half_dt = 0.5 * dt;
    const double half_dt2 = 0.5 * dt * dt;
    const int blocos = (N + BLOCO - 1) / BLOCO;

    if (iter == 1) /* nos outros passos já foi feito pelo anterior */
    {
        verlet_parte1<<<blocos, BLOCO>>>(N, dt, half_dt, half_dt2, d_rx, d_ry, d_rz,
                                         d_vx, d_vy, d_vz, d_ax, d_ay, d_az);
        CK(cudaGetLastError());
        computeAccelerations();
    }
#ifdef TEMPOS_KERNEL
    const int par_atual = par_forcas;
#endif

    CK(cudaMemsetAsync(d_soma, 0, sizeof(Escalares)));
    verlet_junto<<<blocos, BLOCO>>>(N, !ultimo_passo, dt, half_dt, half_dt2, L, 2.0 * m / dt,
                                    d_rx, d_ry, d_rz, d_vx, d_vy, d_vz, d_ax, d_ay, d_az,
                                    d_pe_i, d_soma);
    CK(cudaGetLastError());
    CK(cudaMemcpyAsync(h_soma, d_soma, sizeof(Escalares), cudaMemcpyDeviceToHost));
    CK(cudaEventRecord(ev_copiado));

    if (!ultimo_passo)
        lanca_forcas(); /* passo seguinte: corre enquanto o CPU trata deste */

    CK(cudaEventSynchronize(ev_copiado));
#ifdef TEMPOS_KERNEL
    soma_tempo_forcas(par_atual); /* já acabou: a cópia vem depois dele na stream */
#endif

    PE_atual = 8.0 * epsilon * h_soma->pe; /* cada par conta uma vez, como na Fase 1 */
    V2_atual = h_soma->v2;
    return h_soma->psum / (6.0 * L * L);
}
#else
/* Passo inteiro na GPU: 3 kernels e uma só cópia de volta (os escalares) */
double VelocityVerlet(double dt, int iter, FILE *fp)
{
    (void)iter;
    (void)fp;

    const double half_dt = 0.5 * dt;
    const double half_dt2 = 0.5 * dt * dt;
    const int blocos = (N + BLOCO - 1) / BLOCO;

    CK(cudaMemsetAsync(d_soma, 0, sizeof(Escalares)));

    verlet_parte1<<<blocos, BLOCO>>>(N, dt, half_dt, half_dt2, d_rx, d_ry, d_rz,
                                     d_vx, d_vy, d_vz, d_ax, d_ay, d_az);
    CK(cudaGetLastError());

    computeAccelerations();

    verlet_parte2<<<blocos, BLOCO>>>(N, half_dt, L, 2.0 * m / dt, d_rx, d_ry, d_rz,
                                     d_vx, d_vy, d_vz, d_ax, d_ay, d_az, d_pe_i, d_soma);
    CK(cudaGetLastError());

    Escalares soma;
    CK(cudaMemcpy(&soma, d_soma, sizeof soma, cudaMemcpyDeviceToHost)); /* espera pelo passo */

#ifdef TEMPOS_KERNEL
    soma_tempo_forcas(par_forcas); /* já acabou: a cópia acima vem depois dele na stream */
#endif

#if TILE > 0
    PE_atual = 8.0 * epsilon * soma.pe; /* cada par conta uma vez, como na Fase 1 */
#else
    PE_atual = 8.0 * epsilon * 0.5 * soma.pe; /* cada par conta 2 vezes, como na v1 */
#endif
    V2_atual = soma.v2;
    return soma.psum / (6.0 * L * L);
}
#endif

void initializeVelocities(void)
{
    double vCMx = 0.0, vCMy = 0.0, vCMz = 0.0;
    double vSqdSum = 0.0, lambda;

    for (int i = 0; i < N; i++)
    {
        vx[i] = gaussdist();
        vy[i] = gaussdist();
        vz[i] = gaussdist();
        vCMx += m * vx[i];
        vCMy += m * vy[i];
        vCMz += m * vz[i];
    }

    vCMx /= N * m;
    vCMy /= N * m;
    vCMz /= N * m;

    for (int i = 0; i < N; i++)
    {
        vx[i] -= vCMx;
        vy[i] -= vCMy;
        vz[i] -= vCMz;
        vSqdSum += vx[i] * vx[i] + vy[i] * vy[i] + vz[i] * vz[i];
    }

    lambda = sqrt(3.0 * (N - 1) * Tinit / vSqdSum);

    for (int i = 0; i < N; i++)
    {
        vx[i] *= lambda;
        vy[i] *= lambda;
        vz[i] *= lambda;
    }
}

double gaussdist(void)
{
    static bool available = false;
    static double gset;
    double fac, rsq, v1, v2;

    if (!available)
    {
        do
        {
            v1 = 2.0 * rand() / (double)RAND_MAX - 1.0;
            v2 = 2.0 * rand() / (double)RAND_MAX - 1.0;
            rsq = v1 * v1 + v2 * v2;
        } while (rsq >= 1.0 || rsq == 0.0);

        fac = sqrt(-2.0 * log(rsq) / rsq);
        gset = v1 * fac;
        available = true;
        return v2 * fac;
    }

    available = false;
    return gset;
}
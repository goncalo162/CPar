/*
    MD.cu - dinâmica molecular de Lennard-Jones, versão CUDA (Fase 2).
    Parte do src/MD.cpp + src/newton.c finais da Fase 1, sem o OpenMP.

    OFFLOAD_SO_FORCAS (passo 1): só o cálculo das forças corre na GPU. Em cada passo as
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
static_assert(K_POR_PART > 0 && 32 % K_POR_PART == 0, "K_POR_PART tem de dividir 32 (1 warp)");

#ifndef OFFLOAD_SO_FORCAS
#error "Só existe a versão OFFLOAD_SO_FORCAS (passo 1); a integração na GPU é o passo 2."
#endif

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

/* cudaEvents e tempo acumulado do kernel de forças */
static cudaEvent_t ev_ciclo0, ev_ciclo1, ev_forcas0, ev_forcas1;
static double t_forcas_ms = 0.0;

char atype[10];

void alocar(void);
void libertar(void);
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

            const double i2 = 1.0 / r2; /* a única divisão do par */
            const double i4 = i2 * i2, i6 = i4 * i2, i8 = i4 * i4;
            const double f = i8 * ((i2 + i2) * i4 - 1.0);

            sx += dx * f;
            sy += dy * f;
            sz += dz * f;
            su += i6 * (i6 - 1.0);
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
    computeAccelerations();
    t_forcas_ms = 0.0; /* tempo_kernel_forcas_s só conta os lançamentos do ciclo */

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
    fprintf(stderr, "tempo_kernel_forcas_s=%.6f\n", t_forcas_ms * 1e-3);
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
    double **device[] = {&d_rx, &d_ry, &d_rz, &d_ax, &d_ay, &d_az, &d_pe_i};

    for (double **p : host)
        *p = aloca_host();
    for (double **p : device)
        CK(cudaMalloc(p, N * sizeof(double)));

    CK(cudaEventCreate(&ev_ciclo0));
    CK(cudaEventCreate(&ev_ciclo1));
    CK(cudaEventCreate(&ev_forcas0));
    CK(cudaEventCreate(&ev_forcas1));
}

void libertar(void)
{
    double *host[] = {rx, ry, rz, vx, vy, vz, ax, ay, az, pe_i};
    double *device[] = {d_rx, d_ry, d_rz, d_ax, d_ay, d_az, d_pe_i};

    for (double *p : host)
        free(p);
    for (double *p : device)
        CK(cudaFree(p));

    CK(cudaEventDestroy(ev_ciclo0));
    CK(cudaEventDestroy(ev_ciclo1));
    CK(cudaEventDestroy(ev_forcas0));
    CK(cudaEventDestroy(ev_forcas1));
}

/* Acelerações e energia potencial das posições atuais. */
void computeAccelerations(void)
{
    const size_t bytes = N * sizeof(double);

#ifdef OFFLOAD_SO_FORCAS
    CK(cudaMemcpy(d_rx, rx, bytes, cudaMemcpyHostToDevice));
    CK(cudaMemcpy(d_ry, ry, bytes, cudaMemcpyHostToDevice));
    CK(cudaMemcpy(d_rz, rz, bytes, cudaMemcpyHostToDevice));
#endif

    const int blocos = (N * K_POR_PART + BLOCO - 1) / BLOCO;
    CK(cudaEventRecord(ev_forcas0));
#ifdef KERNEL_V0
    forcas_ingenuo<<<blocos, BLOCO>>>(N, d_rx, d_ry, d_rz, d_ax, d_ay, d_az, d_pe_i);
#else
    forcas_paralelo_j<<<blocos, BLOCO>>>(N, d_rx, d_ry, d_rz, d_ax, d_ay, d_az, d_pe_i);
#endif
    CK(cudaGetLastError());
    CK(cudaEventRecord(ev_forcas1));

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
#endif

    float ms;
    CK(cudaEventSynchronize(ev_forcas1));
    CK(cudaEventElapsedTime(&ms, ev_forcas0, ev_forcas1));
    t_forcas_ms += ms;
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
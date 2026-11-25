#!/usr/bin/env python3
"""Desenha o roofline do MD no A64FX (Deucalion, FX700, 48 cores a 2,0 GHz).

Uso:  python3 roofline_plot.py resultados/roofline.csv [resultados/stream.txt]
Sai:  roofline.png e uma tabela no terminal.

Telhados:
  Tetos de computação (como nos slides de Williams/Patterson, cada um tira UMA forma de paralelismo):
  pico FP     = 48 cores x 2,0 GHz x 32 FLOP/ciclo (2 pipes FMA x 8 doubles x 2) = 3072 GFLOP/s
  w/out FMA   ("mul/add imbalance") = pico / 2   = 1536
  w/out SIMD  (escalar, 1 double em vez de 8) = pico / 8 = 384
  w/out ILP   (1 cadeia dependente por core: latência FMA 9 ciclos x 2 pipes) = pico / 18 ≈ 171
  Tetos de comunicação: Stream (triad, first touch paralelo) e w/out NUMA (dados todos no CMG 0)
  HBM2        = medida com o triad (stream.txt); teórica 1024 GB/s (4 CMG x 256 GB/s)
  L2          = teórica 4 CMG x 512 B/ciclo x 2,0 GHz = 4096 GB/s
Pontos (um por versão):
  FLOPs = fixed + 4 * scale (SVE 512 bits)
  I_HBM = FLOPs / (256 * (bus_read + bus_write))    I_L2 = FLOPs / (256 * l1d_refill)
"""
import csv
import re
import sys

import matplotlib
matplotlib.use("Agg")
import matplotlib.pyplot as plt
import numpy as np

CORES, GHZ = 48, 2.0
PEAK = CORES * GHZ * 32                       # GFLOP/s
BW_HBM_TEO, BW_L2_TEO = 1024.0, 4 * 512 * GHZ  # GB/s
LINE = 256                                     # bytes por linha (L1 e L2 do A64FX)
VL_FACTOR = 512 // 128                         # contador SVE conta blocos de 128 bits

rows = list(csv.DictReader(open(sys.argv[1])))
bw_hbm, origem, bw_nonuma = BW_HBM_TEO, "teórica", None
if len(sys.argv) > 2:
    txt = open(sys.argv[2]).read()
    m = re.search(r"TRIAD_GBS_24B\s+([\d.]+)", txt)
    # O STREAM conta 24 B/elemento, mas o A64FX também lê o array a antes de o escrever
    # (write-allocate): o tráfego real é 32 B/elemento. Os contadores bus_* confirmam-no
    # (razão 1,32 medida). Para o telhado estar nas mesmas unidades dos pontos, usa-se 32/24.
    WA = 32 / 24
    if m:
        bw_hbm, origem = float(m.group(1)) * WA, "triad, tráfego real"
    m = re.search(r"SEMNUMA_GBS_24B\s+([\d.]+)", txt)
    if m:
        bw_nonuma = float(m.group(1)) * WA

pts = []
print(f"{'versão':28s} {'t (s)':>7s} {'GFLOP':>8s} {'GFLOP/s':>8s} {'% pico':>7s} {'I_HBM':>9s} {'I_L2':>7s}")
for r in rows:
    t = float(r["tempo_s"])
    flops = float(r["fixed"]) + VL_FACTOR * float(r["scale"])
    b_hbm = LINE * (float(r["bus_read"] or 0) + float(r["bus_write"] or 0))
    b_l2 = LINE * float(r["l1d_refill"])
    perf = flops / t / 1e9
    i_hbm = flops / b_hbm if b_hbm else float("nan")
    i_l2 = flops / b_l2
    pts.append((r["label"], perf, i_hbm, i_l2))
    print(f"{r['label']:28s} {t:7.3f} {flops/1e9:8.1f} {perf:8.1f} {100*perf/PEAK:6.1f}% {i_hbm:9.1f} {i_l2:7.2f}")

fig, ax = plt.subplots(figsize=(8, 5.5))
x = np.logspace(-2, 4, 400)
ax.plot(x, np.minimum(PEAK, bw_hbm * x), "k-", lw=2, label=f"HBM2 {bw_hbm:.0f} GB/s ({origem})")
ax.plot(x, np.minimum(PEAK, BW_L2_TEO * x), "k--", lw=1, label=f"L2 {BW_L2_TEO:.0f} GB/s (teórica)")
if bw_nonuma:
    ax.plot(x, np.minimum(PEAK, bw_nonuma * x), color="#c2185b", lw=1, ls="-.",
            label=f"w/out NUMA {bw_nonuma:.0f} GB/s")
for val, nome in [(PEAK, "pico DP (SVE+FMA+ILP)"), (PEAK / 2, "w/out FMA"),
                  (PEAK / 8, "w/out SIMD"), (PEAK / 18, "w/out ILP")]:
    ax.axhline(val, color="grey", lw=0.8, ls=":")
    ax.text(1.2e-2, val * 1.06, f"{nome}: {val:.0f} GFLOP/s", fontsize=8, color="grey")
ax.axvline(PEAK / bw_hbm, color="grey", lw=0.5)
ax.text(PEAK / bw_hbm * 1.1, 2, f"ridge HBM ≈ {PEAK/bw_hbm:.1f} FLOP/B", fontsize=8, color="grey")
ax.axvline(PEAK / BW_L2_TEO, color="grey", lw=0.5, ls="--")
ax.text(PEAK / BW_L2_TEO * 1.1, 1.3, f"ridge L2 ≈ {PEAK/BW_L2_TEO:.2f} FLOP/B", fontsize=8, color="grey")

cores = plt.cm.viridis(np.linspace(0, 0.85, len(pts)))
for (nome, perf, i_hbm, i_l2), c in zip(pts, cores):
    if np.isfinite(i_hbm):
        ax.plot(i_hbm, perf, "o", color=c, ms=8, label=f"{nome} (HBM)")
    ax.plot(i_l2, perf, "s", color=c, ms=6, mfc="none", label=f"{nome} (L2)")

ax.set_xscale("log"); ax.set_yscale("log")
ymin = min([1.0] + [p[1] for p in pts])
ax.set_xlim(1e-2, 1e4); ax.set_ylim(10 ** np.floor(np.log10(ymin)), PEAK * 2)
ax.set_xlabel("Intensidade operacional (FLOP/byte)")
ax.set_ylabel("Desempenho (GFLOP/s)")
ax.set_title("Roofline do MD — A64FX, 48 threads")
ax.grid(True, which="both", lw=0.3, alpha=0.5)
ax.legend(fontsize=7, loc="lower right")
fig.tight_layout()
fig.savefig("roofline.png", dpi=200)
print("\n== roofline.png gravado")

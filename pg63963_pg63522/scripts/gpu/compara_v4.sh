#!/bin/bash
#SBATCH -A f202500010hpcvlabuminhog
#SBATCH -p normal-a100-40
#SBATCH -t 00:10:00
#SBATCH --nodes=1
#SBATCH --ntasks=1
#SBATCH --gpus=1
#SBATCH --cpus-per-task=8
#SBATCH --output=out.o%j
#SBATCH --error=err.e%j

# v3 (controlo) e v4 com tiles de 128 e 256, no mesmo job e com as corridas alternadas.
# O trabalho é o do compara_v3.sh. Uso, a partir do Mac:
#   scripts/upload_files.sh scripts/gpu/compara_v3.sh
#   JOB_SCRIPT=scripts/gpu/compara_v4.sh NRUNS=20 scripts/gpu/run_gpu.sh --u
VARIANTES="v3 t128 t256"
declare -A OPC=([v3]="TILE=0 TEMPOS_KERNEL=1" [t128]="TILE=128 PASSO_V4=1 TEMPOS_KERNEL=1" [t256]="TILE=256 PASSO_V4=1 TEMPOS_KERNEL=1")
source scripts/gpu/compara_v3.sh

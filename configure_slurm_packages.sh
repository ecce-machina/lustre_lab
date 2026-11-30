#!/usr/bin/env bash
set -euo pipefail

dnf -y install epel-release

dnf -y install \
    munge \
    munge-libs \
    slurm \
    slurm-slurmd \
    slurm-slurmctld \
    fio

if ! getent group slurm >/dev/null; then
    groupadd --system slurm
fi

if ! id slurm >/dev/null 2>&1; then
    useradd --system --gid slurm \
        --home-dir /var/lib/slurm \
        --no-create-home --shell /sbin/nologin slurm
fi

command -v slurmd >/dev/null
command -v slurmctld >/dev/null

echo "Slurm packages installed."

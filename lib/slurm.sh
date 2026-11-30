#!/usr/bin/env bash

generate_slurm_config() {
    local name ssh_ip topology controller client_names
    local config="$WORKDIR/slurm.conf"

    controller=$(jq -er '
        .nodes | map(select(.role == "client")) |
        sort_by(.index) | .[0].name
    ' "$INVENTORY")

    client_names=$(jq -er '
        .nodes | map(select(.role == "client")) |
        sort_by(.index) | map(.name) | join(",")
    ' "$INVENTORY")

    echo "=== Generating Slurm configuration ==="
    echo "Controller: $controller"
    echo "Compute nodes: $client_names"

    cat > "$config" <<CONFIG
ClusterName=lustre-lab
SlurmctldHost=$controller
SlurmUser=slurm
MpiDefault=none
ProctrackType=proctrack/linuxproc
ReturnToService=2
SlurmctldPidFile=/run/slurmctld.pid
SlurmdPidFile=/run/slurmd.pid
SlurmdSpoolDir=/var/spool/slurmd
StateSaveLocation=/var/spool/slurmctld
SwitchType=switch/none
TaskPlugin=task/none
SchedulerType=sched/backfill
SelectType=select/cons_tres
SelectTypeParameters=CR_Core

CONFIG

    while read -r name ssh_ip; do
        echo "Discovering hardware on $name"

        topology=$(remote "$ssh_ip" \
            'sudo -n slurmd -C' </dev/null |
            awk '/^NodeName=/')

        if [[ "$topology" != "NodeName=$name "* ]]; then
            echo "ERROR: Unexpected topology for $name" >&2
            return 1
        fi

        printf '%s State=UNKNOWN\n' "$topology" >> "$config"
    done < "$WORKDIR/clients"

    printf '\nPartitionName=debug Nodes=%s Default=YES MaxTime=INFINITE State=UP\n' \
        "$client_names" >> "$config"

    cat "$config"
}

distribute_slurm_config() {
    local name ssh_ip
    local config="$WORKDIR/slurm.conf"

    [[ -s "$config" ]] || return 1

    echo "=== Distributing Slurm configuration ==="

    while read -r name ssh_ip; do
        echo "Configuring Slurm on $name"

        remote "$ssh_ip" 'sudo -n bash -c "
            set -e
            install -d -m 0755 /etc/slurm

            tmp=\$(mktemp /etc/slurm/.conf.XXXXXX)
            trap \"rm -f \$tmp\" EXIT

            cat > \"\$tmp\"

            if cmp -s \"\$tmp\" /etc/slurm/slurm.conf; then
                echo \"Slurm configuration unchanged\"
            else
                install -m 0644 -o root -g root \
                    \"\$tmp\" /etc/slurm/slurm.conf
                restorecon /etc/slurm/slurm.conf
                touch /etc/slurm/.reload-required
                echo \"Slurm configuration updated\"
            fi
        "' < "$config"
    done < "$WORKDIR/clients"
}

configure_slurm_services() {
    local name ssh_ip controller_ip

    controller_ip=$(jq -er '
        .nodes | map(select(.role == "client")) |
        sort_by(.index) | .[0].ssh_ip
    ' "$INVENTORY")

    echo "=== Preparing Slurm spool directories ==="

    while read -r name ssh_ip; do
        remote "$ssh_ip" \
            'sudo -n install -d -m 0755 \
                -o root -g root /var/spool/slurmd' \
            </dev/null
    done < "$WORKDIR/clients"

    remote "$controller_ip" \
        'sudo -n install -d -m 0755 \
            -o slurm -g slurm /var/spool/slurmctld' \
        </dev/null

    echo "=== Starting Slurm controller ==="

    activate_slurm_service "$controller_ip" slurmctld

    echo "=== Starting Slurm compute daemons ==="

    while read -r name ssh_ip; do
        echo "Starting slurmd on $name"

        activate_slurm_service "$ssh_ip" slurmd
    done < "$WORKDIR/clients"
}

activate_slurm_service() {
    local ssh_ip=$1
    local service=$2

    remote "$ssh_ip" "sudo -n bash -s -- '$service'" <<'REMOTE'
set -euo pipefail

service=$1
marker=/etc/slurm/.reload-required

if systemctl is-active --quiet "$service"; then
    if [[ -f "$marker" ]]; then
        echo "Restarting $service"
        systemctl restart "$service"
    else
        echo "$service already active; skipping reload"
    fi
else
    echo "Starting $service"
    systemctl enable --now "$service"
fi

systemctl is-active "$service"
REMOTE
}

validate_slurm_cluster() {
    local name ssh_ip controller_ip client_count client_names

    controller_ip=$(jq -er '
        .nodes | map(select(.role == "client")) |
        sort_by(.index) | .[0].ssh_ip
    ' "$INVENTORY")

    client_count=$(jq -er '
        [.nodes[] | select(.role == "client")] | length
    ' "$INVENTORY")

    client_names=$(jq -er '
        [.nodes[] | select(.role == "client") | .name] |
        join(",")
    ' "$INVENTORY")

    echo "=== Validating Slurm controller ==="

    remote "$controller_ip" \
        'sudo -n scontrol ping' </dev/null

    echo "=== Checking Slurm node status ==="

    remote "$controller_ip" \
        'sudo -n sinfo -N -l' </dev/null

    echo "=== Testing distributed job execution ==="

    remote "$controller_ip" \
        "sudo -n timeout 120 srun \
            --immediate=60 \
            --nodes=$client_count \
            --ntasks=$client_count \
            --ntasks-per-node=1 \
            --nodelist=$client_names \
            hostname -s" </dev/null |
        LC_ALL=C sort > "$WORKDIR/slurm-job-hosts"

    awk '{print $1}' "$WORKDIR/clients" |
        LC_ALL=C sort > "$WORKDIR/slurm-expected-hosts"

    diff -u "$WORKDIR/slurm-expected-hosts" \
        "$WORKDIR/slurm-job-hosts"

    cat "$WORKDIR/slurm-job-hosts"

    echo "=== Clearing Slurm reload markers ==="

    while read -r name ssh_ip; do
        remote "$ssh_ip" \
            'sudo -n rm -f /etc/slurm/.reload-required' \
            </dev/null
    done < "$WORKDIR/clients"

    echo "Slurm cluster validation passed."
}

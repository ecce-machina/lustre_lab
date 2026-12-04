#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
INVENTORY=${1:-"$SCRIPT_DIR/.runtime/inventory.json"}

source "$SCRIPT_DIR/lib/ssh.sh"
source "$SCRIPT_DIR/lib/munge.sh"
source "$SCRIPT_DIR/lib/slurm.sh"

command -v jq >/dev/null 2>&1 || {
    echo "ERROR: jq is required but not installed" >&2
    exit 1
}

[[ -r "$INVENTORY" ]] || {
    echo "Inventory is not readable: $INVENTORY" >&2
    exit 1
}

WORKDIR=$(mktemp -d)
trap 'rm -rf "$WORKDIR"' EXIT

REMOTE_DIR=/opt/lustre-lab

# Validate the basic cluster topology.
jq -e '
    (.fsname | type == "string" and length > 0) and
    ([.nodes[] | select(.role == "mds")] | length == 1) and
    ([.nodes[] | select(.role == "oss")] | length > 0) and
    ([.nodes[] | select(.role == "client")] | length > 0)
' "$INVENTORY" >/dev/null

jq -er '.nodes[] | [.name, .private_ip, .ssh_ip] | @tsv' \
    "$INVENTORY" > "$WORKDIR/nodes"

jq -er '.nodes[] | "\(.private_ip) \(.name)"' \
    "$INVENTORY" > "$WORKDIR/hosts"

# Wait for all nodes before configuring anything.
echo "=== Checking node readiness ==="

while read -r name private_ip ssh_ip; do
    echo "Checking $name ($ssh_ip)"
    wait_for_ssh "$ssh_ip"

    actual_name=$(remote "$ssh_ip" 'hostname -s' </dev/null)
    actual_ips=$(remote "$ssh_ip" 'hostname -I' </dev/null)

    if [[ "$actual_name" != "$name" ]] ||
       ! grep -qwF "$private_ip" <<< "$actual_ips"; then
        echo "ERROR: Node identity mismatch" >&2
        echo "Expected: $name $private_ip" >&2
        echo "Actual: $actual_name $actual_ips" >&2
        exit 1
    fi

    echo "Verified $name ($private_ip)"
done < "$WORKDIR/nodes"

# Deploy current configuration scripts.
echo "=== Deploying configuration scripts ==="

SCRIPTS=(
    configure_cluster_hosts.sh
    configure_test_users.sh
    configure_lustre_role.sh
    configure_node_exporter.sh
    configure_harness.sh
    deploy_harness.sh
    prepare_harness.sh
    configure_slurm_client.sh
    configure_slurm_packages.sh
    configure_monitoring.sh
)

while read -r name private_ip ssh_ip; do
    echo "Deploying scripts to $name"

    remote "$ssh_ip" \
        "sudo -n mkdir -p $REMOTE_DIR" </dev/null

    for script in "${SCRIPTS[@]}"; do
        remote "$ssh_ip" \
            "sudo -n tee $REMOTE_DIR/$script >/dev/null" \
            < "$SCRIPT_DIR/$script"
    done
done < "$WORKDIR/nodes"

# Configure hostname resolution.
echo "=== Configuring cluster hostnames ==="

while read -r name private_ip ssh_ip; do
    echo "Configuring hosts on $name"

    remote "$ssh_ip" \
        "sudo -n tee $REMOTE_DIR/cluster.hosts >/dev/null" \
        < "$WORKDIR/hosts"

    remote "$ssh_ip" \
        "sudo -n bash $REMOTE_DIR/configure_cluster_hosts.sh \
         $REMOTE_DIR/cluster.hosts" </dev/null
done < "$WORKDIR/nodes"

# Provision Lustre regression test users.
echo "=== Configuring test users ==="

while read -r name private_ip ssh_ip; do
    echo "Configuring test users on $name"

    remote "$ssh_ip" \
        "sudo -n bash $REMOTE_DIR/configure_test_users.sh" \
        </dev/null
done < "$WORKDIR/nodes"

# Configure and verify inter-node root SSH.
echo "=== Configuring cluster SSH ==="

SSH_USER="$SSH_USER" SSH_KEY="$SSH_KEY" \
    bash "$SCRIPT_DIR/configure_ssh.sh" "$INVENTORY"


FSNAME=$(jq -er '.fsname' "$INVENTORY")
MGS_NID=$(jq -er '.nodes[] | select(.role == "mds") |
    .private_ip + "@tcp"' "$INVENTORY")

echo "=== Initializing MDS ==="

jq -er '.nodes[] | select(.role == "mds") |
    [.name, .ssh_ip, .device] | @tsv' \
    "$INVENTORY" > "$WORKDIR/mds"

while read -r name ssh_ip device; do
    echo "Initializing $name"
    remote "$ssh_ip" \
        "sudo -n bash $REMOTE_DIR/configure_lustre_role.sh \
        --role mds \
        --fsname $FSNAME \
        --mdt-dev $device" </dev/null
done < "$WORKDIR/mds"

echo "=== Initializing OSS nodes ==="

jq -er '.nodes | map(select(.role == "oss")) |
    sort_by(.index)[] |
    [.name, .ssh_ip, .device, .index] | @tsv' \
    "$INVENTORY" > "$WORKDIR/oss"

while read -r name ssh_ip device index; do
    echo "Initializing $name (OST index $index)"
    remote "$ssh_ip" \
        "sudo -n bash $REMOTE_DIR/configure_lustre_role.sh \
        --role oss \
        --fsname $FSNAME \
        --mgs-nid $MGS_NID \
        --ost-dev $device \
        --index-base $index" </dev/null
done < "$WORKDIR/oss"

echo "=== Initializing clients ==="

jq -er '.nodes[] | select(.role == "client") |
    [.name, .ssh_ip] | @tsv' \
    "$INVENTORY" > "$WORKDIR/clients"

while read -r name ssh_ip; do
    echo "Initializing $name"
    remote "$ssh_ip" \
        "sudo -n bash $REMOTE_DIR/configure_lustre_role.sh \
        --role client \
        --fsname $FSNAME \
        --mgs-nid $MGS_NID \
        --mountpoint /mnt/lustre" </dev/null
done < "$WORKDIR/clients"


echo "=== Generating test harness ==="

MDS_HOST=$(jq -er '.nodes[] | select(.role == "mds") |
    .name' "$INVENTORY")

MDS_DEV=$(jq -er '.nodes[] | select(.role == "mds") |
    .device' "$INVENTORY")

OST_HOSTS=$(jq -er '.nodes | map(select(.role == "oss")) |
    sort_by(.index) | map(.name) | join(" ")' "$INVENTORY")

OST_DEVICES=$(jq -er '.nodes | map(select(.role == "oss")) |
    sort_by(.index) | map(.device) | join(" ")' "$INVENTORY")

CLIENT_IP=$(jq -er '.nodes | map(select(.role == "client")) |
    sort_by(.index) | .[0].ssh_ip' "$INVENTORY")

CLIENT_HOSTS=$(jq -er '.nodes | map(select(.role == "client")) |
    sort_by(.index) | map(.name) | join(" ")' "$INVENTORY")

HARNESS_CONFIG="$REMOTE_DIR/harness/cluster.sh"

remote "$CLIENT_IP" \
    "sudo -n env \
    FSNAME='$FSNAME' \
    MGSNID='$MGS_NID' \
    MDS_HOST='$MDS_HOST' \
    MDS_DEV='$MDS_DEV' \
    OST_HOSTS='$OST_HOSTS' \
    LAB_CLIENT_HOSTS='$CLIENT_HOSTS' \
    OST_DEVICES='$OST_DEVICES' \
    bash $REMOTE_DIR/configure_harness.sh" </dev/null

remote "$CLIENT_IP" \
    "sudo -n cat $HARNESS_CONFIG" \
    </dev/null > "$WORKDIR/cluster.sh"

echo "=== Distributing test harness ==="

while read -r name private_ip ssh_ip; do
    echo "Deploying harness to $name"

    remote "$ssh_ip" \
        "sudo -n mkdir -p $REMOTE_DIR/harness" </dev/null

    remote "$ssh_ip" \
        "sudo -n tee $HARNESS_CONFIG >/dev/null" \
        < "$WORKDIR/cluster.sh"
done < "$WORKDIR/nodes"


ENABLE_NODE_EXPORTER=${ENABLE_NODE_EXPORTER:-true}

case "$ENABLE_NODE_EXPORTER" in
    true)
        echo "=== Configuring node exporter ==="

        while read -r name private_ip ssh_ip; do
            echo "Configuring node exporter on $name"

            remote "$ssh_ip" \
                "sudo -n bash $REMOTE_DIR/configure_node_exporter.sh" \
                </dev/null
        done < "$WORKDIR/nodes"
        ;;
    false)
        echo "Skipping node exporter"
        ;;
    *)
        echo "ERROR: ENABLE_NODE_EXPORTER must be true or false" >&2
        exit 1
        ;;
esac


ENABLE_SLURM=${ENABLE_SLURM:-false}

case "$ENABLE_SLURM" in
    true)
        echo "=== Installing Slurm packages ==="

        while read -r name ssh_ip; do
            echo "Installing Slurm on $name"

            remote "$ssh_ip" \
                "sudo -n bash $REMOTE_DIR/configure_slurm_packages.sh" \
                </dev/null
        done < "$WORKDIR/clients"

        configure_munge_key
        configure_munge_services

        generate_slurm_config
        distribute_slurm_config
        configure_slurm_services
        validate_slurm_cluster
        ;;
    false)
        echo "Skipping Slurm provisioning"
        ;;
    *)
        echo "ERROR: ENABLE_SLURM must be true or false" >&2
        exit 1
        ;;
esac


ENABLE_MONITORING=${ENABLE_MONITORING:-false}

case "$ENABLE_MONITORING" in
    true)
        if [[ "$ENABLE_NODE_EXPORTER" != true ]]; then
            echo "ERROR: Monitoring requires node exporter" >&2
            exit 1
        fi

        echo "=== Configuring monitoring ==="

        MDS_IP=$(jq -er '.nodes[] |
            select(.role == "mds") |
            .private_ip' "$INVENTORY")

        OSS_IPS=$(jq -er '[.nodes[] |
            select(.role == "oss") |
            .private_ip] | join(",")' "$INVENTORY")

        CLIENT_IPS=$(jq -er '[.nodes[] |
            select(.role == "client") |
            .private_ip] | join(",")' "$INVENTORY")

        MONITOR_IP=$(jq -er '.nodes |
            map(select(.role == "client")) |
            sort_by(.index) | .[0].ssh_ip' "$INVENTORY")

        remote "$MONITOR_IP" \
            "sudo -n mkdir -p $REMOTE_DIR/monitoring/dashboards" \
            </dev/null

        remote "$MONITOR_IP" \
            "sudo -n tee $REMOTE_DIR/monitoring/dashboards/node-exporter-full.json >/dev/null" \
            < "$SCRIPT_DIR/monitoring/dashboards/node-exporter-full.json"

        remote "$MONITOR_IP" \
            "sudo -n bash $REMOTE_DIR/configure_monitoring.sh \
            --mds-ip '$MDS_IP' \
            --oss-ips '$OSS_IPS' \
            --client-ips '$CLIENT_IPS'" </dev/null

        remote "$MONITOR_IP" \
            'sudo -n systemctl is-active prometheus grafana-server' \
            </dev/null
        ;;
    false)
        echo "Skipping monitoring provisioning"
        ;;
    *)
        echo "ERROR: ENABLE_MONITORING must be true or false" >&2
        exit 1
        ;;
esac

echo "Cluster bootstrap complete."

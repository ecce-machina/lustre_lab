#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
INVENTORY=${1:-"$SCRIPT_DIR/.runtime/inventory.json"}

source "$SCRIPT_DIR/lib/ssh.sh"

command -v jq >/dev/null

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
done < "$WORKDIR/nodes"

# Deploy current configuration scripts.
echo "=== Deploying configuration scripts ==="

SCRIPTS=(
    configure_cluster_hosts.sh
    configure_lustre_role.sh
    configure_harness.sh
    deploy_harness.sh
    prepare_harness.sh
    configure_slurm_client.sh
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

# Configure and verify inter-node root SSH.
echo "=== Configuring cluster SSH ==="

SSH_USER="$SSH_USER" SSH_KEY="$SSH_KEY" \
    bash "$SCRIPT_DIR/configure_ssh.sh" "$INVENTORY"

echo "Cluster bootstrap complete."

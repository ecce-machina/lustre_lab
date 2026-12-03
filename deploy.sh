#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
cd "$SCRIPT_DIR"

die() {
    echo "ERROR: $*" >&2
    exit 1
}

[[ $EUID -ne 0 ]] || die "Run deploy.sh as your regular user"

PROVIDER=${1:-}

case "$PROVIDER" in
    gcp|qemu)
        ;;
    *)
        die "Usage: $0 {gcp|qemu}"
        ;;
esac

command -v jq >/dev/null || die "jq is required"

mkdir -p "$SCRIPT_DIR/.runtime"

CONFIG="$SCRIPT_DIR/.runtime/${PROVIDER}.env"

if [[ -f "$CONFIG" ]]; then
    echo "Loading $CONFIG"
    set -a
    source "$CONFIG"
    set +a
fi

: "${SSH_USER:?Set SSH_USER}"
: "${SSH_KEY:?Set SSH_KEY}"

[[ -r "$SSH_KEY" ]] || die "Cannot read SSH key: $SSH_KEY"

export SSH_USER SSH_KEY

INVENTORY=${INVENTORY:-"$SCRIPT_DIR/.runtime/${PROVIDER}-inventory.json"}

mkdir -p "$(dirname "$INVENTORY")"

STAGING=$(mktemp -d "$SCRIPT_DIR/.runtime/deploy.XXXXXX")
trap 'rm -rf "$STAGING"' EXIT

echo "=== Deploying $PROVIDER infrastructure ==="

case "$PROVIDER" in
    gcp)
        command -v terraform >/dev/null ||
            die "terraform is required"

        terraform -chdir=gcp init
        terraform -chdir=gcp apply

        terraform -chdir=gcp output -json cluster_inventory \
            > "$STAGING/inventory.json"
        ;;

    qemu)
        sudo --preserve-env=OSS_COUNT,CLIENT_COUNT,IMAGE_DIR,BASE_IMAGE,NETWORK_NAME,NETWORK_PREFIX,NETWORK_BRIDGE,DOMAIN_PREFIX,MAC_PREFIX,NETWORK_GATEWAY,MDS_IP,VM_MEMORY,VM_VCPUS,MDT_SIZE,OST_SIZE,FSNAME \
            env INVENTORY="$STAGING/inventory.json" \
            bash "$SCRIPT_DIR/qemu/create_cluster.sh"
        ;;
esac

echo "=== Validating inventory ==="

jq -e '
    (.fsname | type == "string" and length > 0) and
    ([.nodes[] | select(.role == "mds")] | length == 1) and
    ([.nodes[] | select(.role == "oss")] | length > 0) and
    ([.nodes[] | select(.role == "client")] | length > 0) and
    (([.nodes[].name] | unique | length) == (.nodes | length)) and
    (([.nodes[].private_ip] | unique | length) == (.nodes | length))
' "$STAGING/inventory.json" >/dev/null

install -m 600 "$STAGING/inventory.json" "$STAGING/final.json"
mv -f "$STAGING/final.json" "$INVENTORY"

echo "Inventory refreshed: $INVENTORY"

echo "=== Configuring Lustre cluster ==="

bash "$SCRIPT_DIR/configure_cluster.sh" "$INVENTORY"

echo "=== Deployment complete: $PROVIDER ==="

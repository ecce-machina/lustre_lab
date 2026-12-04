#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
cd "$SCRIPT_DIR"

die() {
    echo "ERROR: $*" >&2
    exit 1
}

[[ $EUID -ne 0 ]] ||
    die "Run destroy.sh as your regular user"

PROVIDER=${1:-}

case "$PROVIDER" in
    gcp|qemu) ;;
    *) die "Usage: $0 {gcp|qemu}" ;;
esac

CONFIG="$SCRIPT_DIR/.runtime/${PROVIDER}.env"

if [[ -f "$CONFIG" ]]; then
    set -a
    source "$CONFIG"
    set +a
fi

INVENTORY=${INVENTORY:-"$SCRIPT_DIR/.runtime/${PROVIDER}-inventory.json"}

echo "=== Destroying $PROVIDER infrastructure ==="

case "$PROVIDER" in
    gcp)
        command -v terraform >/dev/null ||
            die "terraform is required"

        terraform -chdir=gcp init
        terraform -chdir=gcp destroy
        ;;

    qemu)
        MANIFEST="$SCRIPT_DIR/.runtime/qemu-manifest.json"

        sudo bash "$SCRIPT_DIR/qemu/destroy_cluster.sh" "$MANIFEST"

        rm -f -- "$MANIFEST"
        ;;
esac

rm -f -- "$INVENTORY"

echo "Inventory removed: $INVENTORY"
echo "=== Destruction complete: $PROVIDER ==="

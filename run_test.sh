#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
cd "$SCRIPT_DIR"

PROVIDER=${1:?Usage: run_test.sh PROVIDER SUITE [ONLY]}
SUITE=${2:?Specify test suite}
ONLY=${3:-}

case "$PROVIDER" in
    gcp|qemu) ;;
    *) echo "Unsupported provider: $PROVIDER" >&2; exit 1 ;;
esac

SUITE=${SUITE%.sh}

[[ "$SUITE" =~ ^[a-zA-Z0-9_-]+$ ]] || exit 1
[[ "$ONLY" =~ ^[a-zA-Z0-9_\ -]*$ ]] || exit 1

CONFIG="$SCRIPT_DIR/.runtime/${PROVIDER}.env"

if [[ -f "$CONFIG" ]]; then
    set -a
    source "$CONFIG"
    set +a
fi

source "$SCRIPT_DIR/lib/ssh.sh"

INVENTORY=${INVENTORY:-"$SCRIPT_DIR/.runtime/${PROVIDER}-inventory.json"}

CLIENT_IP=$(jq -er '
    [.nodes[] | select(.role == "client")]
    | sort_by(.index)
    | .[0].ssh_ip
' "$INVENTORY")

echo "=== Running $SUITE on $CLIENT_IP (ONLY=$ONLY) ==="

remote "$CLIENT_IP" \
    "sudo -n bash -s -- '$SUITE' '$ONLY'" <<'REMOTE'
set -euo pipefail

SUITE=$1
ONLY=$2

cd /usr/lib64/lustre/tests

[[ -f "$SUITE.sh" ]] || {
    echo "Test suite not found: $SUITE.sh" >&2
    exit 1
}

bash /opt/lustre-lab/prepare_harness.sh </dev/null

export CONFIG=/opt/lustre-lab/harness/cluster.sh
export ONLY

bash "$SUITE.sh"
REMOTE

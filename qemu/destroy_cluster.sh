#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)

MANIFEST=${1:-"$SCRIPT_DIR/../.runtime/qemu-manifest.json"}

[[ $EUID -eq 0 ]] || {
    echo "ERROR: Run as root" >&2
    exit 1
}

[[ -r "$MANIFEST" ]] || {
    echo "ERROR: Cannot read manifest: $MANIFEST" >&2
    exit 1
}

python3 "$SCRIPT_DIR/destroy.py" "$MANIFEST"

ARCHIVE="${MANIFEST}.destroyed-$(date +%Y%m%d-%H%M%S)"
mv -- "$MANIFEST" "$ARCHIVE"

echo "Manifest archived: $ARCHIVE"

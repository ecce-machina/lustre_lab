#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)

ACTION=${1:?Specify start or stop}
PROVIDER=${2:?Specify provider}

case "$ACTION" in
    start|stop) ;;
    *) echo "Invalid action: $ACTION" >&2; exit 1 ;;
esac

case "$PROVIDER" in
    qemu|gcp) ;;
    *) echo "Unsupported provider: $PROVIDER" >&2; exit 1 ;;
esac

CONFIG="$SCRIPT_DIR/.runtime/${PROVIDER}.env"

if [[ -f "$CONFIG" ]]; then
    set -a
    source "$CONFIG"
    set +a
fi

source "$SCRIPT_DIR/lib/ssh.sh"

INVENTORY=${INVENTORY:-"$SCRIPT_DIR/.runtime/${PROVIDER}-inventory.json"}

FSNAME=$(jq -er '.fsname' "$INVENTORY")
MGS_NID=$(jq -er '
    [.nodes[] | select(.role == "mds")][0].private_ip
' "$INVENTORY")@tcp

CLIENT_MOUNTPOINT=${CLIENT_MOUNTPOINT:-/mnt/lustrefs}

manage_mount() {
    local ip=$1
    local source=$2
    local target=$3

    remote "$ip" \
        "sudo -n bash -s -- '$ACTION' '$source' '$target'" <<'REMOTE'
set -euo pipefail

action=$1
source=$2
target=$3

if mountpoint -q "$target"; then
    actual=$(findmnt -rn -M "$target" -o SOURCE)
    fstype=$(findmnt -rn -M "$target" -o FSTYPE)

    if [[ -b "$actual" ]]; then
        actual=$(readlink -f "$actual")
    fi

    if [[ -b "$source" ]]; then
        source=$(readlink -f "$source")
    fi

    if [[ "$actual" != "$source" ]] ||
       [[ "$fstype" != lustre && "$fstype" != lustre_tgt ]]; then
        echo "ERROR: Unexpected mount on $target: $actual ($fstype)" >&2
        exit 1
    fi

    if [[ "$action" == stop ]]; then
        umount "$target"
        echo "Unmounted $target"
    else
        echo "Already mounted: $target"
    fi
elif [[ "$action" == start ]]; then
    mkdir -p "$target"
    mount -t lustre "$source" "$target"
    echo "Mounted $source on $target"
else
    echo "Already unmounted: $target"
fi
REMOTE
}

manage_role() {
    local role=$1
    local nodes name ip device index

    nodes=$(jq -r --arg role "$role" '
        [.nodes[] | select(.role == $role)]
        | sort_by(.index)
        | .[]
        | [.name, .ssh_ip, (.device // "-"), .index]
        | @tsv
    ' "$INVENTORY")

    [[ -n "$nodes" ]] || return 0

    while IFS=$'\t' read -r name ip device index; do
        echo "=== $ACTION: $name ==="

        case "$role" in
            mds)
                manage_mount "$ip" "$device" "/mnt/mdt${index}"
                ;;
            oss)
                manage_mount "$ip" "$device" "/mnt/ost${index}"
                ;;
            client)
                manage_mount "$ip" \
                    "${MGS_NID}:/${FSNAME}" "$CLIENT_MOUNTPOINT"

                if [[ "$ACTION" == stop &&
                      "$CLIENT_MOUNTPOINT" != /mnt/lustre ]]; then
                    manage_mount "$ip" \
                        "${MGS_NID}:/${FSNAME}" /mnt/lustre
                fi

                if [[ "$ACTION" == stop &&
                      "$CLIENT_MOUNTPOINT" != /mnt/lustrefs ]]; then
                    manage_mount "$ip" \
                        "${MGS_NID}:/${FSNAME}" /mnt/lustrefs
                fi
                ;;
        esac
    done <<< "$nodes"
}

case "$ACTION" in
    start)
        manage_role mds
        manage_role oss
        manage_role client
        ;;
    stop)
        manage_role client
        manage_role oss
        manage_role mds
        ;;
esac

echo "=== Cluster $ACTION complete ==="

#!/usr/bin/env bash
set -euo pipefail

OSS_COUNT="${OSS_COUNT:-2}"
CLIENT_COUNT="${CLIENT_COUNT:-2}"

IMAGE_DIR="${IMAGE_DIR:-/var/lib/libvirt/images/lustre-lab}"
BASE_IMAGE="${BASE_IMAGE:-${IMAGE_DIR}/base.qcow2}"

NETWORK_NAME="${NETWORK_NAME:-lustre-net}"
NETWORK_PREFIX="${NETWORK_PREFIX:-192.168.150}"
NETWORK_BRIDGE="${NETWORK_BRIDGE:-virbr-lustre}"
DOMAIN_PREFIX="${DOMAIN_PREFIX:-lustre-}"
MAC_PREFIX="${MAC_PREFIX:-52:54:00:10:00}"
NETWORK_GATEWAY="${NETWORK_GATEWAY:-${NETWORK_PREFIX}.1}"

MDS_IP="${MDS_IP:-${NETWORK_PREFIX}.10}"

VM_MEMORY="${VM_MEMORY:-4096}"
VM_VCPUS="${VM_VCPUS:-2}"

MDT_SIZE="${MDT_SIZE:-20G}"
OST_SIZE="${OST_SIZE:-50G}"

die() {
    echo "ERROR: $*" >&2
    exit 1
}

require_cmd() {
    command -v "$1" >/dev/null 2>&1 || die "missing command: $1"
}


create_overlay() {
    local name="$1"
    local path="${IMAGE_DIR}/${name}.qcow2"

    [[ -e "$path" ]] && return 0

    qemu-img create \
        -f qcow2 \
        -F qcow2 \
        -b "$BASE_IMAGE" \
        "$path"
}

create_raw_disk() {
    local path="$1"
    local size="$2"

    [[ -e "$path" ]] && return 0

    qemu-img create -f raw "$path" "$size"
}

ensure_domain_network() {
    local domain="$1"
    local state interfaces tap bridge flags

    state=$(virsh domstate "$domain")

    case "$state" in
        running)
            ;;
        "shut off")
            virsh start "$domain"
            ;;
        *)
            die "Unexpected domain state: $domain ($state)"
            ;;
    esac

    interfaces=$(virsh domiflist "$domain") ||
        die "Cannot list interfaces for $domain"

    tap=$(awk -v net="$NETWORK_NAME"         '$2 == "network" && $3 == net {print $1}'         <<< "$interfaces")

    [[ -n "$tap" && "$tap" != "-" &&
       "$tap" != *$'\n'* ]] ||
        die "Expected exactly one tap for $domain"

    [[ -d "/sys/class/net/$tap" ]] ||
        die "Missing tap interface: $tap"

    bridge=$(readlink "/sys/class/net/$tap/master") ||
        die "$tap is not attached to a bridge"

    [[ "${bridge##*/}" == "$NETWORK_BRIDGE" ]] ||
        die "$tap attached to unexpected bridge: $bridge"

    flags=$(cat "/sys/class/net/$tap/flags")

    if (( (flags & 1) == 0 )); then
        echo "Bringing up $tap ($domain)"
        ip link set dev "$tap" up
    fi

    flags=$(cat "/sys/class/net/$tap/flags")

    (( flags & 1 )) ||
        die "Interface remains down: $tap"

    echo "Verified $domain: $tap -> $NETWORK_BRIDGE"
}

require_cmd virsh
require_cmd virt-install
require_cmd qemu-img
require_cmd jq
require_cmd python3
require_cmd ip

[[ $EUID -eq 0 ]] || die "run as root"
[[ -f "$BASE_IMAGE" ]] || die "base image not found: $BASE_IMAGE"

[[ "$OSS_COUNT" =~ ^[1-9][0-9]*$ ]] &&
    (( OSS_COUNT <= 10 )) ||
    die "OSS_COUNT must be between 1 and 10"

[[ "$CLIENT_COUNT" =~ ^[1-9][0-9]*$ ]] &&
    (( CLIENT_COUNT <= 70 )) ||
    die "CLIENT_COUNT must be between 1 and 70"

mkdir -p "$IMAGE_DIR"

#
# Network
#

if ! virsh net-info "$NETWORK_NAME" >/dev/null 2>&1; then
    cat >/tmp/lustre-net.xml <<EOF
<network>
  <name>${NETWORK_NAME}</name>
  <forward mode='nat'/>
  <bridge name='${NETWORK_BRIDGE}' stp='on' delay='0'/>
  <ip address='${NETWORK_GATEWAY}' netmask='255.255.255.0'>
    <dhcp>
      <range start='${NETWORK_PREFIX}.100' end='${NETWORK_PREFIX}.200'/>
    </dhcp>
  </ip>
</network>
EOF

    virsh net-define /tmp/lustre-net.xml
    virsh net-autostart "$NETWORK_NAME"
fi

NETWORK_ACTIVE="$(
    virsh net-info "$NETWORK_NAME" |
        awk '$1 == "Active:" {print $2}'
)"

if [[ "$NETWORK_ACTIVE" != "yes" ]]; then
    virsh net-start "$NETWORK_NAME"
fi
#
# MDS
#

create_overlay lustre-mds
create_raw_disk "${IMAGE_DIR}/mdt0.raw" "$MDT_SIZE"

virsh net-update "$NETWORK_NAME" add ip-dhcp-host \
    "<host mac='${MAC_PREFIX}:10' name='lustre-mds' ip='${MDS_IP}'/>" \
    --live --config 2>/dev/null || true

if ! virsh dominfo "${DOMAIN_PREFIX}mds" >/dev/null 2>&1; then
    virt-install \
        --name "${DOMAIN_PREFIX}mds" \
        --memory "$VM_MEMORY" \
        --vcpus "$VM_VCPUS" \
        --cpu host-model \
        --os-variant rocky9 \
        --import \
        --disk path="${IMAGE_DIR}/lustre-mds.qcow2",format=qcow2,bus=virtio \
        --disk path="${IMAGE_DIR}/mdt0.raw",format=raw,bus=virtio \
        --network network="${NETWORK_NAME}",model=virtio,mac=${MAC_PREFIX}:10 \
        --graphics none \
        --noautoconsole
fi


#
# OSS nodes
#

for i in $(seq 0 $((OSS_COUNT - 1))); do
    num=$((i + 1))
    ip="${NETWORK_PREFIX}.$((20 + i))"
    mac=$(printf '%s:%02x' "$MAC_PREFIX" $((20 + i)))

    create_overlay "lustre-oss${num}"
    create_raw_disk "${IMAGE_DIR}/ost${i}.raw" "$OST_SIZE"

    virsh net-update "$NETWORK_NAME" add ip-dhcp-host \
        "<host mac='${mac}' name='lustre-oss${num}' ip='${ip}'/>" \
        --live --config 2>/dev/null || true

    if ! virsh dominfo "${DOMAIN_PREFIX}oss${num}" >/dev/null 2>&1; then
        virt-install \
            --name "${DOMAIN_PREFIX}oss${num}" \
            --memory "$VM_MEMORY" \
            --vcpus "$VM_VCPUS" \
            --cpu host-model \
            --os-variant rocky9 \
            --import \
            --disk path="${IMAGE_DIR}/lustre-oss${num}.qcow2",format=qcow2,bus=virtio \
            --disk path="${IMAGE_DIR}/ost${i}.raw",format=raw,bus=virtio \
            --network network="${NETWORK_NAME}",model=virtio,mac="${mac}" \
            --graphics none \
            --noautoconsole
    fi

done

#
# Clients
#

for i in $(seq 0 $((CLIENT_COUNT - 1))); do
    num=$((i + 1))
    ip="${NETWORK_PREFIX}.$((30 + i))"
    mac=$(printf '%s:%02x' "$MAC_PREFIX" $((30 + i)))

    create_overlay "lustre-client${num}"

    virsh net-update "$NETWORK_NAME" add ip-dhcp-host \
        "<host mac='${mac}' name='lustre-client${num}' ip='${ip}'/>" \
        --live --config 2>/dev/null || true

    if ! virsh dominfo "${DOMAIN_PREFIX}client${num}" >/dev/null 2>&1; then
        virt-install \
            --name "${DOMAIN_PREFIX}client${num}" \
            --memory "$VM_MEMORY" \
            --vcpus "$VM_VCPUS" \
            --cpu host-model \
            --os-variant rocky9 \
            --import \
            --disk path="${IMAGE_DIR}/lustre-client${num}.qcow2",format=qcow2,bus=virtio \
            --network network="${NETWORK_NAME}",model=virtio,mac="${mac}" \
            --graphics none \
            --noautoconsole
    fi

done


echo "=== Validating QEMU network interfaces ==="

ensure_domain_network "${DOMAIN_PREFIX}mds"

for ((i=1; i<=OSS_COUNT; i++)); do
    ensure_domain_network "${DOMAIN_PREFIX}oss${i}"
done

for ((i=1; i<=CLIENT_COUNT; i++)); do
    ensure_domain_network "${DOMAIN_PREFIX}client${i}"
done

# Generate provider-independent inventory.
SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
INVENTORY=${INVENTORY:-"$SCRIPT_DIR/../.runtime/inventory.json"}
FSNAME=${FSNAME:-lustrefs}

mkdir -p "$(dirname "$INVENTORY")"

emit_node() {
    local name=$1 role=$2 ip=$3 device=$4 index=$5

    jq -n \
        --arg name "$name" \
        --arg role "$role" \
        --arg ip "$ip" \
        --arg device "$device" \
        --argjson index "$index" \
        '{
            name: $name,
            role: $role,
            private_ip: $ip,
            ssh_ip: $ip,
            device: (if $device == "" then null else $device end),
            index: $index
        }'
}

{
    emit_node lustre-mds mds "$MDS_IP" /dev/vdb 0

    for ((i=0; i<OSS_COUNT; i++)); do
        emit_node "lustre-oss$((i+1))" oss \
            "${NETWORK_PREFIX}.$((20+i))" /dev/vdb "$i"
    done

    for ((i=0; i<CLIENT_COUNT; i++)); do
        emit_node "lustre-client$((i+1))" client \
            "${NETWORK_PREFIX}.$((30+i))" "" "$i"
    done
} | jq -s --arg fsname "$FSNAME" \
    '{fsname: $fsname, nodes: .}' > "$INVENTORY.new"

mv "$INVENTORY.new" "$INVENTORY"

echo "QEMU infrastructure created."
echo "Inventory: $INVENTORY"

# Record provider-specific infrastructure ownership.
MANIFEST=${MANIFEST:-"$SCRIPT_DIR/../.runtime/qemu-manifest.json"}

mkdir -p "$(dirname "$MANIFEST")"

export IMAGE_DIR BASE_IMAGE NETWORK_NAME DOMAIN_PREFIX
export OSS_COUNT CLIENT_COUNT

python3 "$SCRIPT_DIR/manifest.py" > "$MANIFEST.new"
chmod 600 "$MANIFEST.new"

if [[ -e "$MANIFEST" ]]; then
    if ! cmp -s "$MANIFEST.new" "$MANIFEST"; then
        rm -f "$MANIFEST.new"
        die "Infrastructure ownership changed; inspect existing manifest"
    fi
    rm -f "$MANIFEST.new"
else
    mv "$MANIFEST.new" "$MANIFEST"
fi

echo "Infrastructure manifest: $MANIFEST"

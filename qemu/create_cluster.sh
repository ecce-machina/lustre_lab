#!/usr/bin/env bash
set -euo pipefail

OSS_COUNT="${OSS_COUNT:-2}"
CLIENT_COUNT="${CLIENT_COUNT:-2}"

CLUSTER_NAME="${CLUSTER_NAME:-lustre-lab}"
IMAGE_DIR="${IMAGE_DIR:-/home/libvirt/images/${CLUSTER_NAME}}"
BASE_IMAGE="${BASE_IMAGE:-}"

[[ -n "$BASE_IMAGE" ]] || {
    echo "ERROR: BASE_IMAGE must be specified" >&2
    exit 1
}

NETWORK_NAME="${NETWORK_NAME:-${CLUSTER_NAME}-net}"
NETWORK_CIDR="${NETWORK_CIDR:-192.168.151.0/24}"
NETWORK_GATEWAY="${NETWORK_GATEWAY:-192.168.151.1}"

NETWORK_PREFIX="${NETWORK_GATEWAY%.*}"

vm_name() {
  echo "${CLUSTER_NAME}-$1"
}

MDS_IP="${MDS_IP:-${NETWORK_PREFIX}.10}"

VM_MEMORY="${VM_MEMORY:-4096}"
VM_VCPUS="${VM_VCPUS:-2}"

MDT_SIZE="${MDT_SIZE:-20G}"
OST_SIZE="${OST_SIZE:-50G}"

SSH_USER="${SSH_USER:-packer}"
SSH_KEY="${SSH_KEY:-}"
[[ -n "$SSH_KEY" ]] || {
    echo "SSH_KEY must be set (e.g. SSH_KEY=/home/L3/.ssh/lustre_lab)"
    exit 1
}

[[ -f "$SSH_KEY" ]] || {
    echo "SSH private key not found: $SSH_KEY"
    exit 1
}


die() {
    echo "ERROR: $*" >&2
    exit 1
}

require_cmd() {
    command -v "$1" >/dev/null 2>&1 || die "missing command: $1"
}

wait_for_ssh() {
    local ip="$1"

    echo "Waiting for SSH on ${ip}..."

    for _ in $(seq 1 60); do
        if ssh \
            -i "$SSH_KEY" \
            -o IdentitiesOnly=yes \
            -o BatchMode=yes \
            -o StrictHostKeyChecking=no \
            -o UserKnownHostsFile=/dev/null \
            -o ConnectTimeout=2 \
            "${SSH_USER}@${ip}" true 2>/dev/null; then
            return 0
        fi

        sleep 2
    done

    die "SSH did not become available on ${ip}"
}

ensure_vm_network_up() {
    local vm="$1"
    local tap

    tap=$(virsh -c qemu:///system domiflist "$vm" |
        awk -v net="$NETWORK_NAME" '$2 == "network" && $3 == net {print $1; exit}')

    if [[ -z "$tap" || ! -e "/sys/class/net/$tap" ]]; then
        echo "ERROR: No tap interface found for $vm" >&2
        return 1
    fi

    if ! ip link show dev "$tap" | grep -q '<[^>]*UP[,>]'; then
        echo "Bringing up $vm tap interface: $tap"
        ip link set dev "$tap" up
    fi
}

# Execute a command as root on a VM through the packer account.
vm_root() {
    local ip="$1"
    shift

    local cmd
    printf -v cmd '%q ' "$@"

    ssh \
        -i "$SSH_KEY" \
        -o IdentitiesOnly=yes \
        -o BatchMode=yes \
        -o StrictHostKeyChecking=no \
        -o UserKnownHostsFile=/dev/null \
        "${SSH_USER}@${ip}" \
        "sudo -n ${cmd}"
}

configure_cluster_hosts() {
    local inventory
    local ip
    local i
    local -a ips=("$MDS_IP")

    inventory=$(mktemp)
    trap 'rm -f "$inventory"' RETURN

    {
        printf '%s %s\n' "$MDS_IP" "lustre-mds"

        for ((i=1; i<=OSS_COUNT; i++)); do
            ip="${NETWORK_PREFIX}.$((19+i))"
            printf '%s %s\n' "$ip" "lustre-oss${i}"
            ips+=("$ip")
        done

        for ((i=1; i<=CLIENT_COUNT; i++)); do
            ip="${NETWORK_PREFIX}.$((29+i))"
            printf '%s %s\n' "$ip" "lustre-client${i}"
            ips+=("$ip")
        done
    } > "$inventory"

    echo "Configuring /etc/hosts on every Lustre VM..."

    for ip in "${ips[@]}"; do
        # Copy inventory to the VM through the packer SSH account.
        scp -q \
            -i "$SSH_KEY" \
            -o IdentitiesOnly=yes \
            -o BatchMode=yes \
            -o StrictHostKeyChecking=no \
            -o UserKnownHostsFile=/dev/null \
            "$inventory" \
            "${SSH_USER}@${ip}:/tmp/lustre-lab-hosts"

        # Use the existing helper installed by Packer.
        vm_root "$ip" \
            /opt/lustre-lab/configure_cluster_hosts.sh \
            /tmp/lustre-lab-hosts

        # Verify every entry resolves on this VM.
        while read -r _ host; do
            vm_root "$ip" getent hosts "$host" >/dev/null ||
                die "$ip cannot resolve $host"
        done < "$inventory"

        echo "  $ip: hosts configured"
    done
}

bootstrap_root_ssh() {
    local controller_ip="${NETWORK_PREFIX}.30"
    local public_key
    local ip
    local host
    local i

    echo "Configuring root SSH for Lustre harness..."

    # Generate the controller's SSH key once.
    vm_root "$controller_ip" bash -c '
        set -e
        install -d -m 700 /root/.ssh

        if [[ ! -f /root/.ssh/id_ed25519 ]]; then
            ssh-keygen -q -t ed25519 -N "" \
                -f /root/.ssh/id_ed25519
        fi
    '

    public_key="$(
        vm_root "$controller_ip" cat /root/.ssh/id_ed25519.pub
    )"

    # Authorize controller on MDS, OSS nodes and all clients.
    local -a ips=("$MDS_IP")

    for ((i=0; i<OSS_COUNT; i++)); do
        ips+=("${NETWORK_PREFIX}.$((20+i))")
    done

    for ((i=0; i<CLIENT_COUNT; i++)); do
        ips+=("${NETWORK_PREFIX}.$((30+i))")
    done

    for ip in "${ips[@]}"; do
       vm_root "$ip" bash -c '
          set -e
          install -d -m 700 /root/.ssh
          touch /root/.ssh/authorized_keys
          chmod 600 /root/.ssh/authorized_keys

          key="$1"
          grep -qxF "$key" /root/.ssh/authorized_keys ||
              printf "%s\n" "$key" >> /root/.ssh/authorized_keys
      ' bash "$public_key"
    done

    # Accept host keys from the controller.
    local -a hosts=(lustre-mds lustre-client1)

    for ((i=1; i<=OSS_COUNT; i++)); do
        hosts+=("lustre-oss${i}")
    done

    for ((i=2; i<=CLIENT_COUNT; i++)); do
        hosts+=("lustre-client${i}")
    done

    for host in "${hosts[@]}"; do
        vm_root "$controller_ip" \
            ssh -o StrictHostKeyChecking=accept-new \
                -o BatchMode=yes "root@${host}" true
    done

    echo "Root SSH bootstrap complete."
}

configure_test_harness() {
    local controller_ip="${NETWORK_PREFIX}.30"
    local ost_hosts=""
    local ost_devices=""
    local client_hosts=""
    local i

    echo "Configuring upstream Lustre test harness..."

    for ((i=1; i<=OSS_COUNT; i++)); do
        ost_hosts+="lustre-oss${i} "
        ost_devices+="/dev/vdb "
    done

    for ((i=1; i<=CLIENT_COUNT; i++)); do
        client_hosts+="lustre-client${i} "
    done

    # Generate configuration on client1.
    vm_root "$controller_ip" env \
        MDS_DEV=/dev/vdb \
        MGSNID="${MDS_IP}@tcp" \
        OST_HOSTS="$ost_hosts" \
        OST_DEVICES="$ost_devices" \
        /opt/lustre-lab/configure_harness.sh

    # Distribute configuration to storage servers.
    vm_root "$controller_ip" env \
        CONFIG=/opt/lustre-lab/harness/cluster.sh \
        OST_HOSTS="$ost_hosts" \
        /opt/lustre-lab/deploy_harness.sh

    # Unmount all Lustre filesystems so upstream tests control them.
    vm_root "$controller_ip" env \
        CONFIG=/opt/lustre-lab/harness/cluster.sh \
        CLIENT_HOSTS="$client_hosts" \
        /opt/lustre-lab/prepare_harness.sh

    # Verify that remote configuration is accessible.
    vm_root "$controller_ip" \
        pdsh -S -R ssh \
        -w "lustre-mds,$(seq -s, -f 'lustre-oss%.0f' 1 "$OSS_COUNT")" \
        'test -r /opt/lustre-lab/harness/cluster.sh'

    echo "Upstream Lustre test harness ready."
}

MDS_VM="$(vm_name mds)"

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

require_cmd virsh
require_cmd virt-install
require_cmd qemu-img
require_cmd ssh

[[ $EUID -eq 0 ]] || die "run as root"
[[ -f "$BASE_IMAGE" ]] || die "base image not found: $BASE_IMAGE"

# Never reuse existing VM or Lustre target disks during provisioning.
if [[ -d "$IMAGE_DIR" ]]; then
    shopt -s nullglob
    existing_disks=("$IMAGE_DIR"/*.qcow2 "$IMAGE_DIR"/*.raw)
    shopt -u nullglob

    if (( ${#existing_disks[@]} > 0 )); then
        die "deployment directory contains existing disks: $IMAGE_DIR"
    fi
fi

mkdir -p "$IMAGE_DIR"

#
# Network
#

if ! virsh net-info "$NETWORK_NAME" >/dev/null 2>&1; then
    cat >/tmp/lustre-net.xml <<EOF
<network>
  <name>${NETWORK_NAME}</name>
  <forward mode='nat'/>
  <bridge stp='on' delay='0'/>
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
    "<host mac='52:54:00:10:00:10' name='lustre-mds' ip='${MDS_IP}'/>" \
    --live --config 2>/dev/null || true

if ! virsh dominfo "$MDS_VM" >/dev/null 2>&1; then
    virt-install \
        --name "$MDS_VM" \
        --memory "$VM_MEMORY" \
        --vcpus "$VM_VCPUS" \
        --cpu host-model \
        --os-variant rocky9 \
        --import \
        --disk path="${IMAGE_DIR}/lustre-mds.qcow2",format=qcow2,bus=virtio \
        --disk path="${IMAGE_DIR}/mdt0.raw",format=raw,bus=virtio \
        --network network="${NETWORK_NAME}",model=virtio,mac=52:54:00:10:00:10 \
        --graphics none \
        --noautoconsole
fi

ensure_vm_network_up "$MDS_VM"
wait_for_ssh "$MDS_IP"

ssh \
    -i "$SSH_KEY" \
    -o IdentitiesOnly=yes \
    -o StrictHostKeyChecking=no \
    -o UserKnownHostsFile=/dev/null \
    "${SSH_USER}@${MDS_IP}" \
    "sudo /opt/lustre-lab/configure_lustre_role.sh \
        --role mds \
        --fsname lustrefs \
        --mdt-dev /dev/vdb"

#
# OSS nodes
#

for i in $(seq 0 $((OSS_COUNT - 1))); do
    num=$((i + 1))
    ip="${NETWORK_PREFIX}.$((20 + i))"
    mac=$(printf '52:54:00:10:00:%02x' $((20 + i)))

    OSS_VM="$(vm_name "oss${num}")"
    create_overlay "lustre-oss${num}"
    create_raw_disk "${IMAGE_DIR}/ost${i}.raw" "$OST_SIZE"

    virsh net-update "$NETWORK_NAME" add ip-dhcp-host \
        "<host mac='${mac}' name='lustre-oss${num}' ip='${ip}'/>" \
        --live --config 2>/dev/null || true

    if ! virsh dominfo "$OSS_VM" >/dev/null 2>&1; then
        virt-install \
            --name "$OSS_VM" \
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

    ensure_vm_network_up "$OSS_VM"
    wait_for_ssh "$ip"

    ssh \
        -i "$SSH_KEY" \
        -o IdentitiesOnly=yes \
        -o StrictHostKeyChecking=no \
        -o UserKnownHostsFile=/dev/null \
        "${SSH_USER}@${ip}" \
        "sudo /opt/lustre-lab/configure_lustre_role.sh \
            --role oss \
            --fsname lustrefs \
            --mgs-nid ${MDS_IP}@tcp \
            --ost-dev /dev/vdb \
            --index-base ${i}"
done

#
# Clients
#

for i in $(seq 0 $((CLIENT_COUNT - 1))); do
    num=$((i + 1))
    ip="${NETWORK_PREFIX}.$((30 + i))"
    mac=$(printf '52:54:00:10:00:%02x' $((30 + i)))

    create_overlay "lustre-client${num}"
    CLIENT_VM="$(vm_name "client${num}")"

    virsh net-update "$NETWORK_NAME" add ip-dhcp-host \
        "<host mac='${mac}' name='lustre-client${num}' ip='${ip}'/>" \
        --live --config 2>/dev/null || true

    if ! virsh dominfo "$CLIENT_VM" >/dev/null 2>&1; then
        virt-install \
            --name "$CLIENT_VM" \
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

    ensure_vm_network_up "$CLIENT_VM"
    wait_for_ssh "$ip"

    ssh \
        -i "$SSH_KEY" \
        -o IdentitiesOnly=yes \
        -o StrictHostKeyChecking=no \
        -o UserKnownHostsFile=/dev/null \
        "${SSH_USER}@${ip}" \
        "sudo /opt/lustre-lab/configure_lustre_role.sh \
            --role client \
            --fsname lustrefs \
            --mgs-nid ${MDS_IP}@tcp \
            --mountpoint /mnt/lustre"
done

# All VMs are now provisioned
configure_cluster_hosts
bootstrap_root_ssh

# Configure Slurm across Lustre clients.
MUNGE_KEY="$(openssl rand -base64 32)"
CLIENT_RANGE="$(seq -s, -f 'lustre-client%.0f' 1 "$CLIENT_COUNT")"
CONTROLLER_HOST="lustre-client1"

for i in $(seq 0 $((CLIENT_COUNT - 1))); do
    num=$((i + 1))
    ip="${NETWORK_PREFIX}.$((30 + i))"

    if [[ "$num" -eq 1 ]]; then
        role="controller"
    else
        role="compute"
    fi

    ssh \
        -i "$SSH_KEY" \
        -o IdentitiesOnly=yes \
        -o StrictHostKeyChecking=no \
        -o UserKnownHostsFile=/dev/null \
        "${SSH_USER}@${ip}" \
        "sudo /opt/lustre-lab/configure_slurm_client.sh \
            --role ${role} \
            --node-name lustre-client${num} \
            --client-range '${CLIENT_RANGE}' \
            --cpu-per-client ${VM_VCPUS} \
            --controller-host ${CONTROLLER_HOST} \
            --munge-key '${MUNGE_KEY}'"
done

configure_test_harness

echo
echo "Lustre lab created:"
echo "  MDS: ${MDS_IP}"

for i in $(seq 0 $((OSS_COUNT - 1))); do
    echo "  OSS$((i + 1)): ${NETWORK_PREFIX}.$((20 + i))"
done

for i in $(seq 0 $((CLIENT_COUNT - 1))); do
    echo "  Client$((i + 1)): ${NETWORK_PREFIX}.$((30 + i))"
done


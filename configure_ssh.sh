#!/usr/bin/env bash
set -euo pipefail

INVENTORY=${1:?Usage: configure_ssh.sh inventory.json}
SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
source "$SCRIPT_DIR/lib/ssh.sh"

[[ -r "$INVENTORY" ]] || {
    echo "Inventory is not readable: $INVENTORY" >&2
    exit 1
}

command -v jq >/dev/null

WORKDIR=$(mktemp -d)
trap 'rm -rf "$WORKDIR"' EXIT

jq -er '.nodes[] | [.name, .private_ip, .ssh_ip] | @tsv' \
    "$INVENTORY" > "$WORKDIR/nodes"

: > "$WORKDIR/authorized_keys"
: > "$WORKDIR/known_hosts"

# Generate and collect root public keys and server host keys.
while read -r name private_ip ssh_ip; do
    echo "Collecting SSH keys from $name"

    remote "$ssh_ip" 'sudo -n bash -s' \
        >> "$WORKDIR/authorized_keys" <<'REMOTE'
set -euo pipefail

install -d -m 700 /root/.ssh

if [[ ! -f /root/.ssh/id_ed25519 ]]; then
    ssh-keygen -q -t ed25519 -N '' \
        -f /root/.ssh/id_ed25519
fi

ssh-keygen -y -f /root/.ssh/id_ed25519
REMOTE

    host_key=$(remote "$ssh_ip" \
        'sudo -n cat /etc/ssh/ssh_host_ed25519_key.pub' < /dev/null)

    printf '%s,%s %s\n' \
        "$name" "$private_ip" "$host_key" \
        >> "$WORKDIR/known_hosts"

done < "$WORKDIR/nodes"

sort -u "$WORKDIR/authorized_keys" \
    -o "$WORKDIR/authorized_keys"

# Distribute public keys and trusted host keys.
while read -r name private_ip ssh_ip; do
    echo "Configuring SSH trust on $name"

    remote "$ssh_ip" \
        'sudo -n tee /root/.ssh/lustre_lab_authorized_keys >/dev/null' \
        < "$WORKDIR/authorized_keys"

    remote "$ssh_ip" \
        'sudo -n tee /root/.ssh/lustre_lab_known_hosts >/dev/null' \
        < "$WORKDIR/known_hosts"

    remote "$ssh_ip" 'sudo -n bash -s' <<'REMOTE'
set -euo pipefail

cd /root/.ssh

touch authorized_keys known_hosts

cat lustre_lab_authorized_keys >> authorized_keys
cat lustre_lab_known_hosts >> known_hosts

sort -u authorized_keys -o authorized_keys
sort -u known_hosts -o known_hosts

chmod 600 authorized_keys known_hosts
rm -f lustre_lab_authorized_keys lustre_lab_known_hosts

restorecon -RF /root/.ssh
REMOTE

done < "$WORKDIR/nodes"

# Configure root SSH policy for cluster members.
allowed_ips=$(jq -er '[.nodes[].private_ip] | join(",")' "$INVENTORY")

while read -r name private_ip ssh_ip; do
    echo "Configuring sshd policy on $name"

    remote "$ssh_ip" "sudo -n bash -s -- '$allowed_ips'" <<'REMOTE'
set -euo pipefail

allowed_ips=$1
config=/etc/ssh/sshd_config
candidate=$(mktemp)
trap 'rm -f "$candidate"' EXIT

# Remove any previously generated Lustre lab configuration.
awk '
    /^# BEGIN LUSTRE LAB$/ { skip=1; next }
    /^# END LUSTRE LAB$/   { skip=0; next }
    !skip {
        lines[++n] = $0
    }
    END {
        while (n > 0 && lines[n] ~ /^[[:space:]]*$/)
            n--
        for (i = 1; i <= n; i++)
            print lines[i]
    }
' "$config" > "$candidate"

cat >> "$candidate" <<EOF

# BEGIN LUSTRE LAB
Match User root Address $allowed_ips
    PermitRootLogin prohibit-password
    AuthenticationMethods publickey
    AuthorizedKeysFile .ssh/authorized_keys
    AuthorizedKeysCommand none
# END LUSTRE LAB
EOF

# Validate before modifying the live configuration.
sshd -t -f "$candidate"

if ! cmp -s "$candidate" "$config"; then
    echo "SSH configuration changed; reloading sshd"
    cp -a "$config" "${config}.lustre-lab.bak"
    cat "$candidate" > "$config"

    if ! systemctl reload sshd; then
        cp -a "${config}.lustre-lab.bak" "$config"
        systemctl reload sshd
        exit 1
    fi
else
    echo "SSH configuration unchanged; skipping reload"
fi
REMOTE

done < "$WORKDIR/nodes"

# Verify root SSH between every pair of nodes.
while read -r source_name source_private source_ssh; do
    while read -r target_name target_private target_ssh; do
        echo "Verifying $source_name -> $target_name"

        remote "$source_ssh" \
            "sudo -n ssh -n -o BatchMode=yes \
             -o StrictHostKeyChecking=yes \
             -o ConnectTimeout=5 \
             root@$target_name true" \
            < /dev/null

    done < "$WORKDIR/nodes"
done < "$WORKDIR/nodes"

echo "Cluster SSH configuration complete."

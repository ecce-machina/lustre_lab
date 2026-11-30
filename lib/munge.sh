#!/usr/bin/env bash

configure_munge_key() {
    local name ssh_ip hash
    local key_source=""
    local expected_hash=""
    local key_file="$WORKDIR/munge.key"

    echo "=== Discovering existing Munge keys ==="

    while read -r name ssh_ip; do
        hash=$(remote "$ssh_ip" \
            'sudo -n bash -c "
                if test -s /etc/munge/munge.key; then
                    sha256sum /etc/munge/munge.key
                else
                    echo missing
                fi
            "' </dev/null)

        hash=${hash%% *}

        if [[ "$hash" == missing ]]; then
            echo "$name: no Munge key"
            continue
        fi

        if [[ -z "$expected_hash" ]]; then
            expected_hash=$hash
            key_source=$ssh_ip
            echo "$name: selected existing Munge key"
        elif [[ "$hash" != "$expected_hash" ]]; then
            echo "ERROR: Conflicting Munge key on $name" >&2
            return 1
        else
            echo "$name: matching Munge key"
        fi
    done < "$WORKDIR/clients"

    (
        umask 077

        if [[ -n "$key_source" ]]; then
            remote "$key_source" \
                'sudo -n cat /etc/munge/munge.key' \
                </dev/null > "$key_file"
        else
            echo "Generating new Munge key"
            openssl rand 1024 > "$key_file"
        fi
    )

    [[ -s "$key_file" ]] || return 1

    echo "=== Distributing Munge key ==="

    while read -r name ssh_ip; do
        echo "Configuring Munge key on $name"

        remote "$ssh_ip" 'sudo -n bash -c "
            set -e
            umask 077
            install -d -m 0700 -o munge -g munge /etc/munge

            tmp=\$(mktemp /etc/munge/.key.XXXXXX)
            trap \"rm -f \$tmp\" EXIT

            cat > \"\$tmp\"

            if test -s /etc/munge/munge.key; then
                cmp -s \"\$tmp\" /etc/munge/munge.key || exit 1
            else
                install -m 0400 -o munge -g munge \
                    \"\$tmp\" /etc/munge/munge.key
            fi

            chown munge:munge /etc/munge/munge.key
            chmod 0400 /etc/munge/munge.key
            restorecon /etc/munge/munge.key
        "' < "$key_file"
    done < "$WORKDIR/clients"

    rm -f "$key_file"
}

configure_munge_services() {
    local name ssh_ip

    echo "=== Starting Munge services ==="

    while read -r name ssh_ip; do
        echo "Starting Munge on $name"

        remote "$ssh_ip" \
            'sudo -n systemctl enable --now munge &&
             systemctl is-active munge' </dev/null

        remote "$ssh_ip" \
            'sudo -n bash -o pipefail -c "munge -n | unmunge"' \
            </dev/null
    done < "$WORKDIR/clients"
}

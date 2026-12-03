#!/usr/bin/env bash

SSH_USER=${SSH_USER:?Set SSH_USER}
SSH_KEY=${SSH_KEY:?Set SSH_KEY}

[[ -r "$SSH_KEY" ]] || {
    echo "SSH key is not readable: $SSH_KEY" >&2
    exit 1
}

SSH_OPTS=(
    -i "$SSH_KEY"
    -o IdentitiesOnly=yes
    -o BatchMode=yes
    -o StrictHostKeyChecking=accept-new
    -o ConnectTimeout=5
)

remote() {
    local ip=$1
    shift
    ssh "${SSH_OPTS[@]}" "${SSH_USER}@${ip}" "$@"
}

wait_for_ssh() {
    local ip=$1
    local attempt output

    for ((attempt=1; attempt<=60; attempt++)); do
        if output=$(remote "$ip" 'sudo -n true' \
            </dev/null 2>&1); then
            return 0
        fi

        echo "Waiting for SSH and sudo on $ip ($attempt/60)"
        printf '%s\\n' "$output" >&2
        sleep 5
    done

    echo "ERROR: SSH or sudo unavailable on $ip" >&2
    return 1
}

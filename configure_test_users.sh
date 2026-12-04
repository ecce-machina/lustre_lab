#!/usr/bin/env bash
set -euo pipefail

ensure_user() {
    local name=$1
    local uid=$2
    local gid=$2

    if getent group "$name" >/dev/null; then
        if [[ $(getent group "$name" | cut -d: -f3) != "$gid" ]]; then
            echo "ERROR: GID mismatch for $name" >&2
            exit 1
        fi
    else
        groupadd -g "$gid" "$name"
    fi

    if id "$name" >/dev/null 2>&1; then
        if [[ $(id -u "$name") != "$uid" ||
              $(id -g "$name") != "$gid" ]]; then
            echo "ERROR: UID/GID mismatch for $name" >&2
            exit 1
        fi
    else
        useradd -u "$uid" -g "$gid" -m -s /bin/bash "$name"
    fi

    id "$name"
}

ensure_user quota_usr 20001
ensure_user quota_2usr 20002
ensure_user sanityusr 20003
ensure_user sanityusr1 20004

#!/usr/bin/env bash
set -euo pipefail

ROLE=""
FSNAME="lustrefs"
MGS_NID=""
MDT_DEV=""
OST_DEVS=()
INDEX_BASE=0
MOUNTPOINT="/mnt/lustre"
BACKEND="ldiskfs"

while [[ $# -gt 0 ]]; do
  case "$1" in
    --role) ROLE="$2"; shift 2 ;;
    --fsname) FSNAME="$2"; shift 2 ;;
    --mgs-nid) MGS_NID="$2"; shift 2 ;;
    --mdt-dev) MDT_DEV="$2"; shift 2 ;;
    --ost-dev) OST_DEVS+=("$2"); shift 2 ;;
    --index-base) INDEX_BASE="$2"; shift 2 ;;
    --mountpoint) MOUNTPOINT="$2"; shift 2 ;;
	--backend) BACKEND="$2"; shift 2 ;;
    *) echo "Unknown arg: $1"; exit 1 ;;
  esac
done

case "$BACKEND" in
  ldiskfs|zfs) ;;
  *)
    echo "ERROR: Unsupported backend: $BACKEND" >&2
    exit 1
    ;;
esac

validate_existing_target() {
    local info=$1
    local expected_type=$2
    local expected_index=$3
    local expected_target
    local actual_target actual_fs actual_index

    printf -v expected_target '%s-%s%04x' \
        "$FSNAME" "$expected_type" "$expected_index"

    actual_target=$(awk '$1 == "Target:" {print $2}' <<< "$info")
    actual_fs=$(awk '$1 == "Lustre" && $2 == "FS:" {print $3}' <<< "$info")
    actual_index=$(awk '$1 == "Index:" {print $2}' <<< "$info")

    if [[ "$actual_target" != "$expected_target" ||
          "$actual_fs" != "$FSNAME" ||
          "$actual_index" != "$expected_index" ]]; then
        echo "ERROR: Unexpected Lustre target identity" >&2
        echo "Expected: $expected_target (index $expected_index)" >&2
        echo "$info" >&2
        return 1
    fi

    if [[ "$expected_type" == MDT ]]; then
        if ! grep -Eq '\(MDT[[:space:]]+MGS[[:space:]]*\)' <<< "$info"; then
            echo "ERROR: Expected combined MDT/MGS target" >&2
            return 1
        fi
    fi

    echo "Validated existing target $actual_target"
}

validate_blank_device() {
    local dev=$1
    local signatures

    if [[ ! -b "$dev" ]]; then
        echo "ERROR: $dev is not a block device" >&2
        return 1
    fi

    if ! signatures=$(wipefs --no-act --noheadings "$dev"); then
        echo "ERROR: Cannot inspect $dev" >&2
        return 1
    fi

    if [[ -n "$signatures" ]]; then
        echo "ERROR: Existing signatures found on $dev" >&2
        echo "$signatures" >&2
        return 1
    fi
}

ensure_zfs_pool() {
    local dev=$1
    local pool=$2
    local expected actual parent

    if [[ ! -b "$dev" ]]; then
        echo "ERROR: $dev is not a block device" >&2
        return 1
    fi

    expected=$(readlink -f "$dev") || return 1

    if zpool list -H -o name "$pool" >/dev/null 2>&1; then
        actual=$(zpool status -LP "$pool" |
            awk '$1 ~ /^\/dev\// {print $1}') || return 1

        if [[ -b "$actual" && "$actual" != "$expected" ]]; then
            parent=$(lsblk -ndo PKNAME "$actual") || return 1

            if [[ -n "$parent" ]]; then
                actual="/dev/$parent"
            fi
        fi

        if [[ "$actual" != "$expected" ]]; then
            echo "ERROR: Unexpected device for pool $pool" >&2
            echo "Expected: $expected" >&2
            echo "Actual: $actual" >&2
            return 1
        fi

        echo "Validated existing ZFS pool $pool" >&2
        return 0
    fi

    validate_blank_device "$dev" || return 1

    echo "Creating ZFS pool $pool on $dev" >&2
    zpool create -O mountpoint=none "$pool" "$dev"
}

ensure_mounted() {
    local source=$1
    local target=$2
    local expected actual fstype attempt

    expected=$source

    if [[ -b "$source" ]]; then
        expected=$(readlink -f "$source")
    fi

    mkdir -p "$target"

    for ((attempt=1; attempt<=12; attempt++)); do
        if mountpoint -q "$target"; then
            actual=$(findmnt -rn -M "$target" -o SOURCE)
            fstype=$(findmnt -rn -M "$target" -o FSTYPE)

            if [[ -b "$actual" ]]; then
                actual=$(readlink -f "$actual")
            fi

            if [[ "$actual" != "$expected" ]] ||
               { [[ "$fstype" != lustre ]] &&
                 ! [[ -b "$source" && "$fstype" == lustre_tgt ]]; }; then
                echo "ERROR: Unexpected mount on $target" >&2
                echo "Expected: $expected (Lustre filesystem)" >&2
                echo "Actual:   $actual ($fstype)" >&2
                return 1
            fi

            echo "$target correctly mounted from $actual"
            return 0
        fi

        if mount -t lustre "$source" "$target"; then
            echo "Mounted $source on $target"
            return 0
        fi

        echo "Mount failed on $target ($attempt/12)"
        if (( attempt < 12 )); then
            sleep 10
        fi
    done

    echo "ERROR: Failed to mount $source on $target" >&2
    return 1
}

ensure_zfs_target() {
    local dev=$1
    local pool=$2
    local dataset=$3
    local type=$4
    local index=$5
    local source="$pool/$dataset"
    local info
    local args=()

    ensure_zfs_pool "$dev" "$pool" || return 1

    if zfs list -H -o name "$source" >/dev/null 2>&1; then
        if ! info=$(tunefs.lustre --dryrun "$source" 2>&1); then
            echo "ERROR: Cannot validate existing target $source" >&2
            echo "$info" >&2
            return 1
        fi

        validate_existing_target "$info" "$type" "$index" || return 1
        echo "Preserving existing target $source"
        return 0
    fi

    case "$type" in
        MDT)
            args=(--mgs --mdt)
            ;;
        OST)
            args=(--ost --mgsnode="$MGS_NID")
            ;;
        *)
            echo "ERROR: Invalid target type $type" >&2
            return 1
            ;;
    esac

    mkfs.lustre \
        --backfstype=zfs \
        --fsname="$FSNAME" \
        --index="$index" \
        "${args[@]}" \
        "$source"
}

modprobe lnet
modprobe lustre

case "$ROLE" in
  mds)
    [[ -n "$MDT_DEV" ]] || { echo "Missing --mdt-dev"; exit 1; }

    if [[ "$BACKEND" == zfs ]]; then
        ensure_zfs_target "$MDT_DEV" mdtpool mdt0 MDT 0
        ensure_mounted mdtpool/mdt0 /mnt/mdt0
        exit 0
    fi

    if info=$(tunefs.lustre --dryrun "$MDT_DEV" 2>&1); then
      validate_existing_target "$info" MDT 0
      echo "Existing Lustre target found on $MDT_DEV; preserving it"
    else
      validate_blank_device "$MDT_DEV"
      echo "No existing Lustre target found on $MDT_DEV; formatting it"
      mkfs.lustre \
        --fsname="$FSNAME" \
        --mgs \
        --mdt \
        --index=0 \
        "$MDT_DEV"
    fi
    ensure_mounted "$MDT_DEV" /mnt/mdt0
        ;;

  oss)
    [[ "${#OST_DEVS[@]}" -gt 0 ]] || { echo "Missing --ost-dev"; exit 1; }
    [[ -n "$MGS_NID" ]] || { echo "Missing --mgs-nid"; exit 1; }

    i=0
    for dev in "${OST_DEVS[@]}"; do
      index=$((INDEX_BASE + i))

      if [[ "$BACKEND" == zfs ]]; then
          pool="ostpool${index}"
          dataset="ost${index}"

          ensure_zfs_target "$dev" "$pool" "$dataset" OST "$index"
          ensure_mounted "$pool/$dataset" "/mnt/ost${index}"

          i=$((i + 1))
          continue
      fi

      if info=$(tunefs.lustre --dryrun "$dev" 2>&1); then
        validate_existing_target "$info" OST "$index"
        echo "Existing Lustre target found on $dev; preserving it"
      else
        validate_blank_device "$dev"
        echo "No existing Lustre target found on $dev; formatting OST index $index"
        mkfs.lustre \
              --fsname="$FSNAME" \
              --ost \
              --mgsnode="$MGS_NID" \
              --index="$index" \
              "$dev"
      fi
      ensure_mounted "$dev" "/mnt/ost${index}"
      i=$((i + 1))
    done
    ;;

  client)
    [[ -n "$MGS_NID" ]] || { echo "Missing --mgs-nid"; exit 1; }

    ensure_mounted "${MGS_NID}:/${FSNAME}" "$MOUNTPOINT"
    ;;

  *)
    echo "Invalid or missing --role: $ROLE"
    exit 1
    ;;
esac

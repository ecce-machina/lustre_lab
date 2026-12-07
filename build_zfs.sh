
#!/usr/bin/env bash
set -euxo pipefail

ZFS_VERSION="${ZFS_VERSION:-2.3.9}"
ZFS_RELEASE="${ZFS_RELEASE:-2.el9}"
KVER="$(uname -r)"
ARCH="$(uname -m)"

# Verify kernel build prerequisites.
test -d "/usr/src/kernels/$KVER"

# Install OpenZFS repository configuration.
dnf install -y \
    "https://zfsonlinux.org/epel/zfs-release-3-0$(rpm --eval '%{dist}').noarch.rpm"

# Install pinned OpenZFS packages.
dnf --disablerepo=zfs --enablerepo=zfs-2.3 install -y \
    "zfs-${ZFS_VERSION}-${ZFS_RELEASE}" \
    "zfs-dkms-${ZFS_VERSION}-${ZFS_RELEASE}" \
    "libzfs6-devel-${ZFS_VERSION}-${ZFS_RELEASE}"

# Ensure modules are built for the running kernel.
dkms autoinstall -k "$KVER"

# Verify Lustre build prerequisites.
ZFS_DKMS="/var/lib/dkms/zfs/$ZFS_VERSION"
ZFS_OBJ="$ZFS_DKMS/$KVER/$ARCH"

test -f "$ZFS_DKMS/source/zfs.release.in"
test -f "$ZFS_OBJ/zfs_config.h"
test -s "$ZFS_OBJ/Module.symvers"
test -d /usr/include/libzfs
test -d /usr/include/libspl

# Verify runtime support.
depmod -a "$KVER"
modprobe zfs
zfs version

echo "OpenZFS build prerequisites verified for $KVER"


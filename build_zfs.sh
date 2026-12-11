#!/usr/bin/env bash
set -euxo pipefail

ZFS_VERSION="${ZFS_VERSION:-2.3.9}"
ZFS_RELEASE="${ZFS_RELEASE:-2.el9}"
KVER="$(uname -r)"
ARCH="$(uname -m)"

test -d "/usr/src/kernels/$KVER"

# Install build prerequisites.
dnf install -y \
    cpio dnf-plugins-core libtirpc-devel \
    kernel-rpm-macros

# Configure OpenZFS repository.
dnf install -y \
    "https://zfsonlinux.org/epel/zfs-release-3-0$(rpm --eval '%{dist}').noarch.rpm"

# Extract pinned ZFS source without installing DKMS.
BUILD_DIR="$(mktemp -d /var/tmp/zfs-build.XXXXXX)"
cd "$BUILD_DIR"

dnf --disablerepo=zfs --enablerepo=zfs-2.3 download \
    "zfs-dkms-${ZFS_VERSION}-${ZFS_RELEASE}"

rpm2cpio ./zfs-dkms-*.rpm | cpio -idmu

cd "usr/src/zfs-${ZFS_VERSION}"

# Build native kernel RPMs.
./configure \
    --with-config=kernel \
    --with-linux="/usr/src/kernels/$KVER" \
    --with-linux-obj="/usr/src/kernels/$KVER"

make -j"$(nproc)" rpm-kmod

# Install native kernel and userspace packages together.
dnf --disablerepo=zfs --enablerepo=zfs-2.3 install -y \
    "./kmod-zfs-${KVER}-${ZFS_VERSION}-${ZFS_RELEASE}.${ARCH}.rpm" \
    "./kmod-zfs-devel-${ZFS_VERSION}-${ZFS_RELEASE}.${ARCH}.rpm" \
    "./kmod-zfs-devel-${KVER}-${ZFS_VERSION}-${ZFS_RELEASE}.${ARCH}.rpm" \
    "zfs-${ZFS_VERSION}-${ZFS_RELEASE}" \
    "libzfs6-devel-${ZFS_VERSION}-${ZFS_RELEASE}"

# Verify Lustre build prerequisites.
ZFS_SRC="/usr/src/zfs-${ZFS_VERSION}"
ZFS_OBJ="$ZFS_SRC/$KVER"

test -d "$ZFS_SRC/include"
test -f "$ZFS_OBJ/zfs_config.h"
test -s "$ZFS_OBJ/Module.symvers"
test -d /usr/include/libzfs
test -d /usr/include/libspl

# Verify RPM symbol dependency provider.
rpm -q --whatprovides 'ksym(dmu_tx_commit)'

# Verify runtime support.
depmod -a "$KVER"
modprobe zfs
zfs version

echo "OpenZFS build prerequisites verified for $KVER"

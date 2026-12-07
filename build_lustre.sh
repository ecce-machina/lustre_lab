#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
METHOD="source"
LUSTRE_REF="master"

while [[ $# -gt 0 ]]; do
  case "$1" in
    --method) METHOD="$2"; shift 2 ;;
    --lustre-ref) LUSTRE_REF="$2"; shift 2 ;;
    *) echo "Unknown arg: $1"; exit 1 ;;
  esac
done

## Install e2fsprogs with the whamcloud patch for ldiskfs

echo "Downloading and installing e2fsprogs with whamcloud patch"

if [[ "$METHOD" == "source" ]]; then
    KVER="$(uname -r)"

    echo "Building Lustre against kernel: $KVER"

    if [[ ! -d "/usr/src/kernels/$KVER" ]]; then
        echo "ERROR: Missing kernel-devel for running kernel $KVER"
        exit 1
    fi

    if ! rpm -q "kernel-debuginfo-$KVER" >/dev/null; then
        echo "ERROR: Missing kernel-debuginfo for running kernel $KVER"
        exit 1
    fi
fi

wget -r -np -nd -A "*.rpm" https://downloads.whamcloud.com/public/e2fsprogs/latest/el9/RPMS/x86_64/
sudo dnf -y install *.rpm

install_from_source() {
    echo "Installing OpenZFS build prerequisites"
    export ZFS_VERSION="${ZFS_VERSION:-2.3.9}"
    bash "$SCRIPT_DIR/build_zfs.sh"

    echo "Installing kernel sources"

    ## Install RPMS tools deps
    dnf -y install \
        kernel-abi-stablelists \
        kernel-rpm-macros
    ## Download kernel sources 
    dnf download --source kernel-$(uname -r)
    rpm -ihv kernel*rpm
    cd ~/rpmbuild/SOURCES
    ## FIXME using uname -r
    tar -xf linux*tar.xz
    KVER=$(uname -r)
    KVER_NOARCH=${KVER%.*}

    cp /boot/config-"$KVER" "$HOME/rpmbuild/SOURCES/linux-$KVER_NOARCH/.config"


    ## Lustre build and install

    echo "Building and setting up lustre "

    cd 
    git clone https://github.com/lustre/lustre-release.git
    cd lustre-release/
    git checkout "$LUSTRE_REF"
    git describe --always --tags --dirty

    ./autogen.sh

    ZFS_DKMS="/var/lib/dkms/zfs/$ZFS_VERSION"
    ZFS_OBJ="$ZFS_DKMS/$(uname -r)/$(uname -m)"

    ./configure --enable-server --enable-ldiskfs \
        --with-zfs="$ZFS_DKMS/source" \
        --with-zfs-obj="$ZFS_OBJ"
    make
    make rpms

	echo "RPM arguments passed to dnf:"
	printf '%s\n' \
	  ./kmod-lustre-[0-9]*.x86_64.rpm \
	  ./kmod-lustre-osd-zfs-[0-9]*.x86_64.rpm \
	  ./kmod-lustre-osd-ldiskfs-[0-9]*.x86_64.rpm \
	  ./kmod-lustre-tests-[0-9]*.x86_64.rpm \
	  ./lustre-[0-9]*.x86_64.rpm \
      ./lustre-devel-[0-9]*.x86_64.rpm \
	  ./lustre-tests-[0-9]*.x86_64.rpm \
	  ./lustre-osd-ldiskfs-mount-[0-9]*.x86_64.rpm \
      ./lustre-osd-zfs-mount-[0-9]*.x86_64.rpm \
	  ./lustre-iokit-[0-9]*.x86_64.rpm

	echo "Generated Lustre RPMs:"
	ls -lh ./*.rpm

	rm -f ./*.src.rpm

	dnf -y install \
	  ./kmod-lustre-[0-9]*.x86_64.rpm \
	  ./kmod-lustre-osd-ldiskfs-[0-9]*.x86_64.rpm \
      ./kmod-lustre-osd-zfs-[0-9]*.x86_64.rpm \
	  ./kmod-lustre-tests-[0-9]*.x86_64.rpm \
	  ./lustre-[0-9]*.x86_64.rpm \
      ./lustre-devel-[0-9]*.x86_64.rpm \
	  ./lustre-tests-[0-9]*.x86_64.rpm \
	  ./lustre-osd-ldiskfs-mount-[0-9]*.x86_64.rpm \
      ./lustre-osd-zfs-mount-[0-9]*.x86_64.rpm \
	  ./lustre-iokit-[0-9]*.x86_64.rpm
}

install_from_rpms() {
  echo "Installing Lustre server RPMs"

  dnf -y install wget

  mkdir -p /tmp/lustre-rpms
  cd /tmp/lustre-rpms

  wget -r -np -nd -A "*.rpm" \
    https://downloads.whamcloud.com/public/lustre/lustre-2.17.0/el9.7/server/RPMS/x86_64/

  sudo dnf -y install \
  ./kernel-5.14.0-611.13.1_lustre.el9.x86_64.rpm \
  ./kernel-core-5.14.0-611.13.1_lustre.el9.x86_64.rpm \
  ./kernel-modules-5.14.0-611.13.1_lustre.el9.x86_64.rpm \
  ./kernel-modules-core-5.14.0-611.13.1_lustre.el9.x86_64.rpm \
  ./kernel-modules-extra-5.14.0-611.13.1_lustre.el9.x86_64.rpm \
  ./kmod-lustre-2.17.0-1.el9.x86_64.rpm \
  ./kmod-lustre-osd-ldiskfs-2.17.0-1.el9.x86_64.rpm \
  ./lustre-2.17.0-1.el9.x86_64.rpm \
  ./lustre-osd-ldiskfs-mount-2.17.0-1.el9.x86_64.rpm \
  ./lustre-iokit-2.17.0-1.el9.x86_64.rpm 
}

post_install() {
  depmod -a
  echo "Installed Lustre RPMs:"
  rpm -qa | grep -i lustre | sort

  echo "Module files present:"
  find /lib/modules \
    \( -name 'lustre.ko*' -o -name 'lnet.ko*' -o -name 'ldiskfs.ko*' -o -name 'osd_ldiskfs.ko*' \) \
    -print || true
}

case "$METHOD" in
    source)
        install_from_source
        ;;
    rpm)
        install_from_rpms
        ;;
    *)
        echo "Invalid method: $METHOD"
        exit 1
        ;;
esac

post_install

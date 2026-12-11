packer {
  required_plugins {
    googlecompute = {
      source  = "github.com/hashicorp/googlecompute"
      version = "~> 1"
    }
  }
}

variable "project_id" {
  type = string
}

variable "zone" {
  type    = string
  default = "us-central1-a"
}

variable "machine_type" {
  type    = string
  default = "n2-standard-4"
}

variable "disk_size" {
  type    = number
  default = 100
}

variable "repo_url" {
  type    = string
  default = "https://github.com/ecce-machina/lustre_lab.git"
}

variable "repo_ref" {
  type    = string
  default = "main"
}

variable "lustre_ref" {
  type    = string
  default = "master"
}

variable "image_family" {
  type    = string
  default = "lustre-lab-rocky9"
}

variable "image_name_prefix" {
  type    = string
  default = "lustre-lab-rocky9"
}

variable "build_method" {
  type    = string
  default = "rpm"
}

variable "kernel_version" {
  type    = string
  default = ""
}

locals {
  timestamp       = regex_replace(timestamp(), "[- TZ:]", "")
  lustre_ref_safe = regex_replace(lower(var.lustre_ref), "[^a-z0-9-]", "-")
}


source "googlecompute" "lustre" {
  project_id   = var.project_id
  zone         = var.zone
  machine_type = var.machine_type

  ssh_username = "rocky"

  source_image_family     = "rocky-linux-9"
  source_image_project_id = ["rocky-linux-cloud"]

  image_name        = "${var.image_name_prefix}-${local.lustre_ref_safe}-${local.timestamp}"
  image_description = "Rocky Linux 9 with Lustre server kernel and modules"
  image_family      = var.image_family

  metadata = {
    enable-oslogin     = "FALSE"
    serial-port-enable = "TRUE"
  }
  disk_size = var.disk_size

  image_labels = {
    project = "lustre-lab"
    purpose = "lustre-lab"
    os      = "rocky-9"
    lustre  = "2-17-0"
  }
}

build {
  name    = "lustre-lab-gcp"
  sources = ["source.googlecompute.lustre"]

  provisioner "shell" {
    inline = [
      "sudo mkdir -p /etc/systemd/journald.conf.d",
      "echo -e '[Journal]\\nForwardToConsole=yes\\nMaxLevelConsole=debug' | sudo tee /etc/systemd/journald.conf.d/packer-debug.conf",
      "sudo systemctl restart systemd-journald",
      "sudo dmesg -n 8"
    ]
  }

  provisioner "shell" {
    execute_command = "chmod +x {{ .Path }}; sudo -E {{ .Vars }} {{ .Path }}"

    environment_vars = [
      "REPO_URL=${var.repo_url}",
      "REPO_REF=${var.repo_ref}",
      "KERNEL_VERSION=${var.kernel_version}",
    ]

    inline = [
      "set -euxo pipefail",
      "dnf -y install git",
      "rm -rf /opt/lustre-lab",
      "git clone --branch \"$REPO_REF\" --depth 1 \"$REPO_URL\" /opt/lustre-lab",
      "cd /opt/lustre-lab",
      "bash install_pkgs.sh",
      "touch /opt/lustre-lab/.packages_done",
    ]
  }

  provisioner "shell" {
    execute_command   = "chmod +x {{ .Path }}; sudo -E {{ .Vars }} {{ .Path }}"
    expect_disconnect = true

    inline = [
      "sync",
      "systemctl reboot",
    ]
  }

  provisioner "shell" {
    pause_before    = "30s"
    execute_command = "chmod +x {{ .Path }}; sudo -E {{ .Vars }} {{ .Path }}"

    inline = [
      "set -euxo pipefail",
      "cd /opt/lustre-lab",
      <<-EOT
        if bash build_lustre.sh --method ${var.build_method} --lustre-ref ${var.lustre_ref} > /var/log/lustre-build.log 2>&1; then
          BUILD_RC=0
        else
          BUILD_RC=$?
        fi
        echo "$BUILD_RC" > /var/log/lustre-build.exit
        tail -100 /var/log/lustre-build.log
        if [ "$BUILD_RC" -ne 0 ]; then
          exit "$BUILD_RC"
        fi
      EOT
      ,
      <<-EOT
      if [[ "${var.build_method}" == "source" ]]; then
          echo "Selecting kernel for source-built Lustre modules"

          LUSTRE_KERNEL="$(
            find /lib/modules -type f -path '*/extra/lustre/fs/lustre.ko*' -printf '%h\n' |
			  cut -d/ -f4 |
              sort -V |
              tail -1
          )"
        else
          echo "Selecting Whamcloud Lustre kernel"

          LUSTRE_KERNEL="$(
            rpm -qa --qf '%%{NAME} %%{VERSION}-%%{RELEASE}.%%{ARCH}\n' |
              awk '$1 == "kernel" && $2 ~ /_lustre/ {print $2}' |
              sort -V |
              tail -1
          )"
        fi

        if [[ -z "$LUSTRE_KERNEL" ]]; then
          echo "ERROR: could not determine Lustre kernel for build method ${var.build_method}"
          rpm -qa | grep '^kernel' | sort || true
          find /lib/modules -name 'lustre.ko*' -print || true
          exit 1
        fi

        echo "Selected Lustre kernel: $LUSTRE_KERNEL"
        echo "$LUSTRE_KERNEL" > /opt/lustre-lab/.lustre_kernel

        grubby --set-default "/boot/vmlinuz-$LUSTRE_KERNEL"

        touch /opt/lustre-lab/.build_done
      EOT
    ]
  }

  provisioner "shell" {
    execute_command   = "chmod +x {{ .Path }}; sudo -E {{ .Vars }} {{ .Path }}"
    expect_disconnect = true

    inline = [
      "sync",
      "systemctl reboot",
    ]
  }

  provisioner "shell" {
    pause_before    = "30s"
    execute_command = "chmod +x {{ .Path }}; sudo -E {{ .Vars }} {{ .Path }}"

    inline = [
      "set -euxo pipefail",
      <<-EOT
        LUSTRE_KERNEL="$(cat /opt/lustre-lab/.lustre_kernel)"

        echo "Expected kernel: $LUSTRE_KERNEL"
        echo "Running kernel:  $(uname -r)"

        test "$(uname -r)" = "$LUSTRE_KERNEL"

        depmod -a

        modprobe lustre
        modprobe ldiskfs
        modprobe osd_ldiskfs

        if [[ "${var.build_method}" == "source" ]]; then
          modprobe zfs
          modprobe osd_zfs
        fi

        find "/lib/modules/$(uname -r)" \
          \( \
            -name 'lustre.ko*' -o \
            -name 'lnet.ko*' -o \
            -name 'ldiskfs.ko*' -o \
            -name 'osd_ldiskfs.ko*' \
          \) -print

        lsmod | grep -E 'lustre|lnet|ldiskfs|osd'

        touch /opt/lustre-lab/.modules_verified
        touch /opt/lustre-lab/IMAGE_BUILD_DONE
      EOT
    ]
  }

  provisioner "shell" {
    execute_command = "chmod +x {{ .Path }}; sudo -E {{ .Vars }} {{ .Path }}"

    inline = [
      "dnf clean all",
      "rm -rf /var/cache/dnf/*",
      "sync",
    ]
  }
}


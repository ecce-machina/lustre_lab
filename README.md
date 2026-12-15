# lustre_lab

A reproducible Lustre test environment for filesystem development,
regression testing, troubleshooting, and failure reproduction.

## Supported infrastructure providers

| Provider | Infrastructure | Common provisioning |
| --- | --- | --- |
| QEMU/KVM | libvirt | Supported and tested |
| Google Cloud (GCP) | Terraform | Supported and tested |
| Amazon Web Services (AWS) | Terraform | Legacy provider |

## Supported filesystem backends

| Backend | Description |
| --- | --- |
| ldiskfs | Default Lustre storage backend |
| ZFS | Alternative storage backend using OpenZFS |

Filesystem backend selection is independent of the
infrastructure provider.

## Quick start

Deploy a cluster, run an upstream Lustre test, and destroy
the infrastructure.

### QEMU

```bash
./deploy.sh qemu
./run_test.sh qemu sanity 1
./destroy.sh qemu
```

### GCP

```bash
./deploy.sh gcp
./run_test.sh gcp sanity 1
./destroy.sh gcp
```


### Filesystem backend selection

The default filesystem backend is ldiskfs.

To deploy a ZFS-backed Lustre cluster:

```bash
BACKEND=zfs ./deploy.sh qemu
BACKEND=zfs ./deploy.sh gcp
```

To explicitly select ldiskfs:

```bash
BACKEND=ldiskfs ./deploy.sh qemu
BACKEND=ldiskfs ./deploy.sh gcp
```

Backend selection applies to both MDT and OST targets.
The upstream test harness configuration is generated
accordingly.

ZFS requires a compatible source-built image and fresh
target devices or existing compatible ZFS targets.


Other test suites can be executed using the same interface:

```bash
./run_test.sh qemu sanity-quota 30
./run_test.sh gcp sanity-lfsck 18e
```

## Architecture

Infrastructure creation is provider-specific. Cluster
configuration and test execution are provider-independent.

```text
                     Packer
                        |
                Reusable VM images
                        |
              +---------+---------+
              |                   |
             QEMU                GCP
              |                   |
           libvirt            Terraform
              |                   |
              +---------+---------+
                        |
                  inventory.json
                        |
              configure_cluster.sh
                        |
               Configured cluster
                        |
                  run_test.sh
```

### Image build layer

Packer builds reusable VM images for QEMU and GCP using
common package installation and Lustre build scripts.

Source-built images include support for both ldiskfs and ZFS.
The ZFS build produces native kernel module RPMs to satisfy
Lustre's kernel symbol dependencies.

Both Packer templates support explicit kernel version
selection through the `kernel_version` variable.

A validated image build combination is:

| Component | Version |
| --- | --- |
| Lustre | v2_17_59 |
| OpenZFS | 2.3.9 |
| Kernel | 5.14.0-687.61.1.el9_8.x86_64 |

The filesystem backend is selected at deployment time,
rather than at image build time.


### Infrastructure layer

Each backend is responsible for:

- Virtual machines
- Networking
- Storage devices
- Initial administrative SSH access
- Inventory generation
- Infrastructure destruction

GCP uses Terraform state to track resource ownership.

QEMU uses a provider-specific JSON manifest containing domain
UUIDs, disk paths, and network identity.

### Common provisioning layer

The common provisioning layer consumes the inventory and
configures:

- Hostname resolution
- Passwordless root SSH between cluster nodes
- MGS/MDT and OSS/OST targets
- Lustre clients
- Upstream Lustre test harness
- Optional Slurm services
- Optional Prometheus and Grafana monitoring

The common provisioning layer does not depend on Terraform
or libvirt.

### Deployment orchestration

`deploy.sh` is the top-level deployment entry point. It:

1. Loads the provider-specific environment settings.
2. Creates or updates the infrastructure.
3. Generates the provider-independent cluster inventory.
4. Invokes `configure_cluster.sh` with that inventory.

### Configuring existing infrastructure

The common provisioning layer can also be invoked independently
of infrastructure creation.

For example, to configure an existing QEMU cluster with ZFS:

```bash
(
    set -a
    source .runtime/qemu.env
    set +a

    export BACKEND=zfs

    bash configure_cluster.sh .runtime/qemu-inventory.json
)
```

The same procedure applies to GCP using the corresponding
environment and inventory files.

This is useful when developing or debugging provisioning
scripts without recreating virtual machines.

Before invoking the configuration script directly, verify
that the inventory describes the current infrastructure,
all nodes are reachable, and the target devices are suitable
for the selected filesystem backend.


## Configuration

Local deployment settings are stored in:

```text
.runtime/gcp.env
.runtime/qemu.env
```

These files are excluded from version control.

Both backends require administrative SSH access:

```bash
SSH_USER=<administrative-user>
SSH_KEY=<path-to-private-key>
```

Optional services:

```bash
ENABLE_NODE_EXPORTER=true
ENABLE_SLURM=false
ENABLE_MONITORING=false
```

Monitoring requires node exporter to be enabled.

### QEMU configuration example

```bash
IMAGE_DIR=/var/lib/libvirt/images/lustre-lab
BASE_IMAGE=/path/to/lustre-lab-rocky9.qcow2

NETWORK_NAME=lustre-net
NETWORK_PREFIX=192.168.150
NETWORK_BRIDGE=virbr-lustre
DOMAIN_PREFIX=lustre-
MAC_PREFIX=52:54:00:10:00

OSS_COUNT=2
CLIENT_COUNT=2

VM_MEMORY=4096
VM_VCPUS=2

MDT_SIZE=20G
OST_SIZE=50G

SSH_USER=packer
SSH_KEY=$HOME/.ssh/id_ed25519

ENABLE_SLURM=false
ENABLE_MONITORING=false
```

Use distinct network names, subnets, MAC prefixes, domain
prefixes, and image directories for independent clusters.

### GCP configuration example

```bash
SSH_USER=<gcp-ssh-user>
SSH_KEY=$HOME/.ssh/google_compute_engine

ENABLE_SLURM=true
ENABLE_MONITORING=true
```

Infrastructure settings, including machine types, disk sizes,
and node counts, are managed through Terraform variables
under `gcp/`.

## Runtime files

| File | Purpose |
| --- | --- |
| `.runtime/gcp.env` | GCP deployment settings |
| `.runtime/qemu.env` | QEMU deployment settings |
| `.runtime/gcp-inventory.json` | GCP cluster inventory |
| `.runtime/qemu-inventory.json` | QEMU cluster inventory |
| `.runtime/qemu-manifest.json` | QEMU infrastructure ownership |

The inventory is the common interface between infrastructure
creation and cluster provisioning.

The QEMU manifest is used exclusively for infrastructure
ownership validation and destruction.

## Test execution

```bash
./run_test.sh <provider> <suite> [ONLY]
```

The test runner connects to the first client, prepares the
cluster for upstream testing, and executes the requested
Lustre test suite as root.

Example:

```bash
./run_test.sh qemu sanity-quota 30
```

The upstream test framework controls filesystem setup and
cleanup. Tests may modify or destroy filesystem contents.

Do not use the test runner against production filesystems.

## Destruction

```bash
./destroy.sh <provider>
```

Both backends require confirmation before destruction.

GCP uses Terraform to remove managed infrastructure,
including target disks.

QEMU validates the recorded infrastructure identities
before removing domains and their network.

Current QEMU limitations:

- Disk files are preserved and reused on subsequent deployments.
- Domains are forcibly stopped rather than gracefully shut down.
- Stop workloads and unmount Lustre before destruction.
- Partially completed destruction may require manual recovery.
- The wrapper manages one selected QEMU deployment at a time.

The Packer base image is preserved.

When switching between ldiskfs and ZFS, fresh target devices
are required. Existing targets are not automatically converted
or overwritten.

For QEMU, archive or remove the preserved cluster disks after
destroying the domains and before deploying with a different
filesystem backend.

Do not replace a QEMU base image while existing QCOW2 overlays
depend on it.

## Backend documentation

- [QEMU/KVM](qemu/README.md)
- [Google Cloud](gcp/README.md)
- [AWS](aws/README.md)

The AWS backend has not yet been migrated to the common
deployment and test execution workflow.

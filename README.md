# lustre_lab

A reproducible Lustre test environment for filesystem development,
regression testing, troubleshooting, and failure reproduction.

## Supported backends

| Backend | Infrastructure | Common provisioning |
| --- | --- | --- |
| QEMU/KVM | libvirt | Supported and tested |
| Google Cloud (GCP) | Terraform | Supported and tested |
| Amazon Web Services (AWS) | Terraform | Legacy backend |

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

## Backend documentation

- [QEMU/KVM](qemu/README.md)
- [Google Cloud](gcp/README.md)
- [AWS](aws/README.md)

The AWS backend has not yet been migrated to the common
deployment and test execution workflow.

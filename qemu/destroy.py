#!/usr/bin/env python3

import json
import sys
import xml.etree.ElementTree as ET
from pathlib import Path

from manifest import virsh, require


def preflight(manifest):
    require(manifest["version"] == 1, "Unsupported manifest")
    require(manifest["provider"] == "qemu", "Wrong provider")

    domains = manifest["domains"]
    network = manifest["network"]
    image_dir = Path(manifest["image_dir"]).resolve()
    base_image = Path(manifest["base_image"]).resolve()

    require(domains, "Empty domain list")

    owned = {d["uuid"] for d in domains}
    disks = {
        Path(p)
        for d in domains
        for p in d["disks"]
    }

    require(
        len(owned) == len(domains),
        "Duplicate domain UUIDs"
    )

    require(
        len(disks) == sum(len(d["disks"]) for d in domains),
        "Duplicate disk paths"
    )

    require(
        virsh("net-uuid", network["name"]) == network["uuid"],
        "Network UUID mismatch"
    )

    for path in disks:
        require(path.is_file(), f"Missing disk: {path}")
        require(not path.is_symlink(), f"Symlink: {path}")
        require(path.resolve() == path, f"Noncanonical path: {path}")
        require(path.parent == image_dir, f"Unexpected path: {path}")
        require(path != base_image, "Base image in deletion list")
        require(path.stat().st_nlink == 1, f"Hard-linked disk: {path}")

    for domain in domains:
        require(
            virsh("domuuid", domain["name"]) == domain["uuid"],
            f"Domain UUID mismatch: {domain['name']}"
        )

    for uuid in virsh("list", "--all", "--uuid").splitlines():
        if not uuid.strip():
            continue

        live = ET.fromstring(virsh("dumpxml", uuid))

        roots = [live]

        persistent = virsh("dominfo", uuid)

        if any(
            line.startswith("Persistent:") and
            line.split()[-1] == "yes"
            for line in persistent.splitlines()
        ):
            roots.append(ET.fromstring(
                virsh("dumpxml", uuid, "--inactive")
            ))

        for root in roots:
            name = root.findtext("name")

            if uuid in owned:
                domain = next(
                    d for d in domains if d["uuid"] == uuid
                )

                attached = set()

                for disk in root.findall("./devices/disk"):
                    if disk.get("device") != "disk":
                        continue

                    source = disk.find("source")

                    require(
                        disk.get("type") == "file"
                        and source is not None
                        and source.get("file"),
                        f"Unexpected disk on {name}"
                    )

                    attached.add(
                        Path(source.get("file")).resolve()
                    )

                require(
                    attached == set(map(Path, domain["disks"])),
                    f"Disk attachments changed on {name}"
                )

            else:
                for source in root.findall(".//disk//source"):
                    for attr in ("file", "dev"):
                        value = source.get(attr)

                        if value:
                            require(
                                Path(value).resolve() not in disks,
                                f"Shared disk detected on {name}: {value}"
                            )

                for interface in root.findall("./devices/interface"):
                    source = interface.find("source")

                    if source is not None:
                        require(
                            source.get("network") != network["name"],
                            f"Unrelated network consumer: {name}"
                        )

    print("=== Validated destruction plan ===")

    print("\nDomains:")
    for domain in domains:
        print(f"  {domain['name']} ({domain['uuid']})")

    print("\nDisks:")
    for path in sorted(disks):
        print(f"  {path}")

    print("\nNetwork:")
    print(f"  {network['name']} ({network['uuid']})")

    print("\nPreserved base image:")
    print(f"  {base_image}")

    print("\nPreflight passed. Nothing deleted.")



def destroy(manifest):
    preflight(manifest)

    network = manifest["network"]

    print("\nWARNING: All listed virtual machines will be removed.")
    print("Disk files will be preserved.")

    expected = network["name"]
    answer = input(f"Type {expected} to confirm destruction: ")

    require(answer == expected, "Destruction cancelled")

    # Revalidate after confirmation.
    preflight(manifest)

    # Clients first, then OSS nodes, then MDS.
    for domain in reversed(manifest["domains"]):
        uuid = domain["uuid"]
        name = domain["name"]

        print(f"Removing domain: {name}", flush=True)

        state = virsh("domstate", uuid)

        if state != "shut off":
            virsh("destroy", uuid)

        virsh("undefine", uuid)

    print(f"Removing network: {network['name']}", flush=True)

    info = virsh("net-info", network["uuid"])

    if any(
        line.startswith("Active:") and
        line.split()[-1] == "yes"
        for line in info.splitlines()
    ):
        virsh("net-destroy", network["uuid"])

    virsh("net-undefine", network["uuid"])

    print("\nQEMU domains and network removed.")
    print("Disk files preserved.")


if __name__ == "__main__":
    try:
        require(len(sys.argv) == 2, "Specify manifest path")

        with open(sys.argv[1]) as f:
            manifest = json.load(f)

        destroy(manifest)

    except Exception as exc:
        sys.exit(f"ERROR: {exc}")

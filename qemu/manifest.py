#!/usr/bin/env python3

import json
import os
import subprocess
import sys
import xml.etree.ElementTree as ET
from pathlib import Path


def virsh(*args):
    return subprocess.check_output(
        ["virsh", "-c", "qemu:///system", *args],
        text=True
    ).strip()


def require(condition, message):
    if not condition:
        raise RuntimeError(message)


def capture():
    image_dir = Path(os.environ["IMAGE_DIR"]).resolve()
    base_image = Path(os.environ["BASE_IMAGE"]).resolve()
    network = os.environ["NETWORK_NAME"]
    prefix = os.environ["DOMAIN_PREFIX"]

    oss_count = int(os.environ.get("OSS_COUNT", "2"))
    client_count = int(os.environ.get("CLIENT_COUNT", "2"))

    expected = [
        ("mds", ["lustre-mds.qcow2", "mdt0.raw"])
    ]

    for i in range(oss_count):
        expected.append((
            f"oss{i+1}",
            [f"lustre-oss{i+1}.qcow2", f"ost{i}.raw"]
        ))

    for i in range(client_count):
        expected.append((
            f"client{i+1}",
            [f"lustre-client{i+1}.qcow2"]
        ))

    domains = []

    for suffix, filenames in expected:
        name = prefix + suffix
        root = ET.fromstring(virsh("dumpxml", name, "--inactive"))

        disks = []

        for disk in root.findall("./devices/disk"):
            if disk.get("device") != "disk":
                continue

            source = disk.find("source")
            require(
                disk.get("type") == "file"
                and source is not None
                and source.get("file"),
                f"Unexpected disk type on {name}"
            )

            path = Path(source.get("file")).resolve()

            require(
                path.parent == image_dir,
                f"Unexpected disk location: {path}"
            )
            require(path != base_image, "Base image attached directly")
            require(path.is_file(), f"Missing disk: {path}")

            disks.append(str(path))

        wanted = sorted(
            str(image_dir / filename)
            for filename in filenames
        )

        require(
            sorted(disks) == wanted,
            f"Disk configuration mismatch on {name}"
        )

        interfaces = root.findall("./devices/interface")

        require(
            len(interfaces) == 1
            and interfaces[0].get("type") == "network"
            and interfaces[0].find("source") is not None
            and interfaces[0].find("source").get("network") == network,
            f"Network mismatch on {name}"
        )

        domains.append({
            "name": name,
            "uuid": root.findtext("uuid"),
            "disks": disks
        })

    return {
        "version": 1,
        "provider": "qemu",
        "image_dir": str(image_dir),
        "base_image": str(base_image),
        "network": {
            "name": network,
            "uuid": virsh("net-uuid", network)
        },
        "domains": domains
    }


if __name__ == "__main__":
    try:
        print(json.dumps(capture(), indent=2))
    except Exception as exc:
        sys.exit(f"ERROR: {exc}")

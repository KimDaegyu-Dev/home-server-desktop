#!/usr/bin/env python3
"""List the images the running cluster uses that the zot registry does not hold.

Read-only. Run on the K3s host (sudo, for k3s kubectl):
    sudo python3 scripts/check_registry_coverage.py
With nothing missing, registry_strict can be turned on in the inventory. A missing
image belongs in the catalog's pinned versions or in hauler/extra-images.txt;
a localhost/home-server/* one is pushed by its build script.

--images-file FILE reads the references from a file, one per line, instead of the cluster.
"""
import json
import os
import shutil
import subprocess
import sys
import urllib.error
import urllib.request

from gen_hauler_manifest import normalize

REGISTRY = os.environ.get("REGISTRY_ADDRESS", "127.0.0.1:5000")
ACCEPT = ", ".join((
    "application/vnd.oci.image.manifest.v1+json",
    "application/vnd.oci.image.index.v1+json",
    "application/vnd.docker.distribution.manifest.v2+json",
    "application/vnd.docker.distribution.manifest.list.v2+json",
))


def cluster_images() -> set[str]:
    kubectl = ["kubectl"] if shutil.which("kubectl") else ["k3s", "kubectl"]
    result = subprocess.run([*kubectl, "get", "pods", "--all-namespaces", "--output", "json"],
                            capture_output=True, text=True)
    if result.returncode:
        sys.exit(f"kubectl failed: {result.stderr.strip()}")
    found: set[str] = set()
    for pod in json.loads(result.stdout)["items"]:
        for kind in ("containers", "initContainers", "ephemeralContainers"):
            for container in pod["spec"].get(kind) or []:
                found.add(container["image"])
    return found


def in_registry(image: str) -> bool:
    """Ask zot the way the K3s mirror does: the path without the registry host."""
    path = normalize(image).split("/", 1)[1]
    if "@" in path:
        name, reference = path.split("@", 1)
        name = name.rsplit(":", 1)[0] if ":" in name.rsplit("/", 1)[-1] else name
    elif ":" in path.rsplit("/", 1)[-1]:
        name, reference = path.rsplit(":", 1)
    else:
        name, reference = path, "latest"
    request = urllib.request.Request(
        f"http://{REGISTRY}/v2/{name}/manifests/{reference}", method="HEAD", headers={"Accept": ACCEPT})
    try:
        with urllib.request.urlopen(request, timeout=30):
            return True
    except urllib.error.HTTPError as error:
        if error.code == 404:
            return False
        raise


def main() -> int:
    if sys.argv[1:2] == ["--images-file"] and len(sys.argv) == 3:
        with open(sys.argv[2], encoding="utf-8") as handle:
            images = {line.strip() for line in handle if line.strip()}
    elif sys.argv[1:]:
        sys.exit(__doc__)
    else:
        images = cluster_images()
    try:
        missing = sorted(image for image in images if not in_registry(image))
    except urllib.error.URLError as error:
        sys.exit(f"The registry at {REGISTRY} does not answer: {error.reason}")
    for image in missing:
        print("MISSING", image)
    print(f"{len(images)} image(s) in use, {len(missing)} not in the registry")
    return 1 if missing else 0


if __name__ == "__main__":
    sys.exit(main())

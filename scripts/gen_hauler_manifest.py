#!/usr/bin/env python3
"""Write hauler/manifest.yaml: every image and chart this repository deploys.

Sources:
  - images in apps/ and infra/ manifests
  - each Helm chart in clusters/wsl/apps, rendered with the catalog's values (needs helm)
  - the K3s, Argo CD and KSOPS releases pinned in versions.yml (needs network)
  - hauler/extra-images.txt: images no manifest names (operators start them, or they
    come from another repository)

Run without arguments to regenerate (needs PyYAML, helm, network).
--check is offline: it fails when the inputs changed since the manifest was written.
"""
import hashlib
import json
import subprocess
import sys
import urllib.parse
import urllib.request
from pathlib import Path

import yaml

ROOT = Path(__file__).resolve().parents[1]
OUT = ROOT / "hauler/manifest.yaml"
EXTRA = ROOT / "hauler/extra-images.txt"
LOCAL_PREFIX = "localhost/home-server/"  # built by scripts/build-*.sh and pushed to zot
PLATFORM = "linux/amd64"
# Kinds that charts look up before rendering; other applications here install them.
API_VERSIONS = (
    "clickhouse.com/v1alpha1/ClickHouseCluster",
    "clickhouse.com/v1alpha1/KeeperCluster",
    "cert-manager.io/v1/Certificate",
    "monitoring.coreos.com/v1/ServiceMonitor",
    "monitoring.coreos.com/v1/PodMonitor",
    "monitoring.coreos.com/v1/PrometheusRule",
)


class Loader(yaml.SafeLoader):
    pass


Loader.add_multi_constructor("!", lambda loader, suffix, node: None)


def docs(text: str) -> list[dict]:
    return [doc for doc in yaml.load_all(text, Loader=Loader) if isinstance(doc, dict)]


def images_in(node):
    if isinstance(node, dict):
        if isinstance(node.get("image"), str):
            yield node["image"]
        for value in node.values():
            yield from images_in(value)
    elif isinstance(node, list):
        for value in node:
            yield from images_in(value)


def normalize(image: str) -> str:
    """Full reference with the registry host, as containerd resolves it."""
    first, _, rest = image.partition("/")
    if not rest:
        return f"docker.io/library/{image}"
    if first == "docker.io" and "/" not in rest:
        return f"docker.io/library/{rest}"
    if "." in first or ":" in first or first == "localhost":
        return image
    return f"docker.io/{image}"


def pinned(image: str) -> bool:
    last = image.rsplit("/", 1)[-1]
    return "@sha256:" in image or (":" in last and not last.endswith(":latest"))


def versions() -> dict:
    return yaml.safe_load((ROOT / "versions.yml").read_text(encoding="utf-8"))


def manifest_images() -> set[str]:
    found: set[str] = set()
    for directory in ("apps", "infra"):
        for path in sorted((ROOT / directory).rglob("*.yaml")):
            for doc in docs(path.read_text(encoding="utf-8")):
                found.update(images_in(doc))
    return found


def charts() -> list[dict]:
    found = []
    for path in sorted((ROOT / "clusters/wsl/apps").rglob("*.yaml")):
        for app in docs(path.read_text(encoding="utf-8")):
            source = (app.get("spec") or {}).get("source") or {}
            if app.get("kind") != "Application" or "chart" not in source:
                continue
            repo = source["repoURL"]
            found.append({
                "app": app["metadata"]["name"],
                "name": source["chart"],
                "repoURL": repo if "://" in repo else f"oci://{repo}",
                "version": str(source["targetRevision"]),
                "release": (source.get("helm") or {}).get("releaseName", app["metadata"]["name"]),
                "namespace": (app["spec"].get("destination") or {}).get("namespace", "default"),
                "values": (source.get("helm") or {}).get("values", ""),
            })
    return found


def extra_images() -> list[str]:
    if not EXTRA.is_file():
        return []
    lines = (line.split("#", 1)[0].strip() for line in EXTRA.read_text(encoding="utf-8").splitlines())
    return [line for line in lines if line]


def fingerprint() -> str:
    release = versions()
    inputs = {
        "k3s": release["k3s"],
        "argocd": release["argocd"],
        "ksops": release["ksops"],
        "images": sorted(manifest_images()),
        "charts": charts(),
        "extra": extra_images(),
    }
    return hashlib.sha256(json.dumps(inputs, sort_keys=True).encode()).hexdigest()


def fetch(url: str) -> str:
    with urllib.request.urlopen(url, timeout=60) as response:
        return response.read().decode()


def render(chart: dict, kube_version: str) -> set[str]:
    command = ["helm", "template", chart["release"], "--namespace", chart["namespace"],
               "--version", chart["version"], "--kube-version", kube_version, "--values", "-"]
    for api_version in API_VERSIONS:
        command += ["--api-versions", api_version]
    if chart["repoURL"].startswith("oci://"):
        command.insert(3, f"{chart['repoURL']}/{chart['name']}")
    else:
        command[3:3] = [chart["name"], "--repo", chart["repoURL"]]
    result = subprocess.run(command, input=chart["values"], capture_output=True, text=True)
    if result.returncode:
        sys.exit(f"helm template failed for {chart['app']}: {result.stderr.strip()}")
    found: set[str] = set()
    for doc in docs(result.stdout):
        found.update(images_in(doc))
    return found


def generate() -> None:
    release = versions()
    k3s, argocd = release["k3s"], release["argocd"]
    sources: dict[str, set[str]] = {}

    def add(image: str, source: str) -> None:
        if image.startswith(LOCAL_PREFIX):
            return
        sources.setdefault(normalize(image), set()).add(source)

    for image in manifest_images():
        add(image, "manifests")
    all_charts = charts()
    for chart in all_charts:
        for image in render(chart, k3s.split("+")[0].lstrip("v")):
            add(image, f"chart {chart['app']}")
    k3s_release = f"https://github.com/k3s-io/k3s/releases/download/{urllib.parse.quote(k3s)}"
    for image in fetch(f"{k3s_release}/k3s-images.txt").split():
        add(image, "k3s")
    argocd_install = f"https://raw.githubusercontent.com/argoproj/argo-cd/{argocd}/manifests/install.yaml"
    for doc in docs(fetch(argocd_install)):
        for image in images_in(doc):
            add(image, "argocd")
    add(f"docker.io/viaductoss/ksops:{release['ksops']}", "argocd repo server (KSOPS)")
    for image in extra_images():
        add(image, "extra-images.txt")

    # zot stores an image under its path without the registry host, as the K3s
    # mirror asks for it. Two registries with the same path and tag would collide.
    seen: dict[str, str] = {}
    for image in sources:
        key = image.split("/", 1)[1].split("@")[0]
        if key in seen:
            sys.exit(f"{image} and {seen[key]} would share one name in the registry")
        seen[key] = image

    entries = []
    for image in sorted(sources):
        entry = {"name": image}
        if "@sha256:" not in image:
            # A digest names the multi-platform index, so those are kept whole.
            entry["platform"] = PLATFORM
        entries.append((entry, ", ".join(sorted(sources[image]))))

    lines = [
        "# Generated by scripts/gen_hauler_manifest.py. Do not edit: change the catalog,",
        "# versions.yml or hauler/extra-images.txt and run the script again.",
        f"# inputs: {fingerprint()}",
        "apiVersion: content.hauler.cattle.io/v1",
        "kind: Images",
        "metadata:",
        "  name: home-server-images",
        "spec:",
        "  images:",
    ]
    for entry, source in entries:
        lines.append(f"    - name: {entry['name']}  # {source}")
        if "platform" in entry:
            lines.append(f"      platform: {entry['platform']}")
    lines += [
        "---",
        "apiVersion: content.hauler.cattle.io/v1",
        "kind: Charts",
        "metadata:",
        "  name: home-server-charts",
        "spec:",
        "  charts:",
    ]
    for chart in all_charts:
        lines += [
            f"    - name: {chart['name']}  # {chart['app']}",
            f"      repoURL: {chart['repoURL']}",
            f"      version: {json.dumps(chart['version'])}",
        ]
    lines += [
        "---",
        "apiVersion: content.hauler.cattle.io/v1",
        "kind: Files",
        "metadata:",
        "  name: home-server-files",
        "spec:",
        "  files:",
        f"    - path: https://raw.githubusercontent.com/k3s-io/k3s/{urllib.parse.quote(k3s)}/install.sh",
        "      name: k3s-install.sh",
        f"    - path: {k3s_release}/k3s",
        "      name: k3s",
        f"    - path: {argocd_install}",
        "      name: argocd-install.yaml",
    ]
    OUT.write_text("\n".join(lines) + "\n", encoding="utf-8")
    print(f"Wrote {OUT.relative_to(ROOT)}: {len(entries)} images, {len(all_charts)} charts")
    for image in sorted(sources):
        if not pinned(image):
            print(f"WARN  not pinned: {image} ({', '.join(sorted(sources[image]))})")


def check() -> int:
    if not OUT.is_file():
        print("FAIL hauler/manifest.yaml is missing: run scripts/gen_hauler_manifest.py")
        return 1
    recorded = next((line.split(": ", 1)[1] for line in OUT.read_text(encoding="utf-8").splitlines()
                     if line.startswith("# inputs: ")), "")
    if recorded != fingerprint():
        print("FAIL hauler/manifest.yaml is out of date: run scripts/gen_hauler_manifest.py")
        return 1
    return 0


if __name__ == "__main__":
    if sys.argv[1:] == ["--check"]:
        sys.exit(check())
    if sys.argv[1:]:
        sys.exit(__doc__)
    generate()

#!/usr/bin/env python3
"""Offline checks for the GitOps tree. Needs PyYAML and kubectl (or k3s).

Helm chart applications are not rendered; only their catalog entries are checked.
"""
import shutil
import subprocess
import sys
import tempfile
from pathlib import Path

import yaml

ROOT = Path(__file__).resolve().parents[1]
REPO_URL = "https://github.com/KimDaegyu-Dev/home-server-desktop.git"
PROTECT = "Prune=false,Delete=false"
errors: list[str] = []


class Loader(yaml.SafeLoader):
    """Reject duplicate keys and accept Authentik's custom tags."""


def mapping(loader, node):
    keys = [loader.construct_object(key, deep=True) for key, _ in node.value if key.value != "<<"]
    duplicates = {str(key) for key in keys if keys.count(key) > 1}
    if duplicates:
        raise yaml.constructor.ConstructorError(
            None, None, f"duplicate key {sorted(duplicates)}", node.start_mark)
    return yaml.SafeLoader.construct_mapping(loader, node, deep=True)


Loader.add_constructor("tag:yaml.org,2002:map", mapping)
Loader.add_multi_constructor("!", lambda loader, suffix, node: None)


def load(text: str, where: str) -> list[dict]:
    try:
        return [doc for doc in yaml.load_all(text, Loader=Loader) if isinstance(doc, dict)]
    except yaml.YAMLError as error:
        errors.append(f"{where}: {error}")
        return []


def check_files() -> None:
    for directory in ("clusters", "apps", "infra", "ansible"):
        for path in sorted((ROOT / directory).rglob("*.y*ml")):
            load(path.read_text(encoding="utf-8"), str(path.relative_to(ROOT)))


def check_catalog() -> None:
    names: set[str] = set()
    used: set[str] = set()
    apps = ROOT / "clusters/wsl/apps"
    for path in sorted((apps / "catalog").glob("*.yaml")):
        for app in load(path.read_text(encoding="utf-8"), path.name):
            name = app["metadata"]["name"]
            if name in names:
                errors.append(f"{path.name}: duplicate application name {name}")
            names.add(name)
            source = app["spec"]["source"]
            if source["repoURL"] == REPO_URL:
                used.add(source["path"])
                if not (ROOT / source["path"] / "kustomization.yaml").is_file():
                    errors.append(f"{path.name}: {source['path']} has no kustomization.yaml")
            if "chart" in source and source.get("targetRevision") in (None, "", "*", "HEAD"):
                errors.append(f"{path.name}: chart version is not pinned")
    for kustomization in sorted([*ROOT.glob("apps/*/kustomization.yaml"), *ROOT.glob("infra/*/kustomization.yaml")]):
        directory = str(kustomization.parent.relative_to(ROOT))
        if directory not in used:
            errors.append(f"{directory}: no catalog entry deploys it")
    for app_set in load((apps / "application-set.yaml").read_text(encoding="utf-8"), "application-set.yaml"):
        if app_set["spec"].get("syncPolicy", {}).get("preserveResourcesOnDeletion") is not True:
            errors.append("application-set.yaml: preserveResourcesOnDeletion must be true")


def containers(node):
    if isinstance(node, dict):
        if isinstance(node.get("image"), str):
            yield node["image"]
        for value in node.values():
            yield from containers(value)
    elif isinstance(node, list):
        for value in node:
            yield from containers(value)


def check_encrypted() -> None:
    """A *.sops.yaml file must be encrypted, and only those files may be KSOPS inputs."""
    tracked = [path for top in ("apps", "infra", "clusters") for path in (ROOT / top).rglob("*.sops.yaml")]
    for path in sorted(tracked):
        where = str(path.relative_to(ROOT))
        for doc in load(path.read_text(encoding="utf-8"), where):
            values = [value for section in ("data", "stringData") for value in (doc.get(section) or {}).values()]
            if "sops" not in doc or not all(isinstance(value, str) and value.startswith("ENC[") for value in values):
                errors.append(f"{where}: not encrypted. Encrypt it with: sops encrypt -i {where}")
    generators = [path for top in ("apps", "infra") for path in (ROOT / top).rglob("secret-generator.yaml")]
    for generator in sorted(generators):
        for doc in load(generator.read_text(encoding="utf-8"), str(generator.relative_to(ROOT))):
            for name in doc.get("files") or []:
                if not name.endswith(".sops.yaml") or not (generator.parent / name).is_file():
                    errors.append(f"{generator.relative_to(ROOT)}: {name} is missing or not a *.sops.yaml file")


def render(kubectl: list[str], directory: Path) -> subprocess.CompletedProcess:
    """kubectl kustomize, without the KSOPS generator: this check has no key to decrypt with."""
    kustomization = yaml.load((directory / "kustomization.yaml").read_text(encoding="utf-8"), Loader=Loader)
    if "generators" not in kustomization:
        return subprocess.run([*kubectl, "kustomize", str(directory)], capture_output=True, text=True)
    with tempfile.TemporaryDirectory() as scratch:
        copy = Path(scratch) / directory.name
        shutil.copytree(directory, copy)
        del kustomization["generators"]
        (copy / "kustomization.yaml").write_text(yaml.safe_dump(kustomization), encoding="utf-8")
        return subprocess.run([*kubectl, "kustomize", str(copy)], capture_output=True, text=True)


def check_rendered() -> None:
    kubectl = ["kubectl"] if shutil.which("kubectl") else ["k3s", "kubectl"]
    for kustomization in sorted([*ROOT.glob("apps/*/kustomization.yaml"), *ROOT.glob("infra/*/kustomization.yaml")]):
        directory = str(kustomization.parent.relative_to(ROOT))
        result = render(kubectl, kustomization.parent)
        if result.returncode:
            errors.append(f"{directory}: kustomize failed: {result.stderr.strip().splitlines()[-1]}")
            continue
        for doc in load(result.stdout, directory):
            name = doc.get("metadata", {}).get("name")
            if doc.get("kind") == "PersistentVolumeClaim":
                annotations = doc["metadata"].get("annotations") or {}
                if PROTECT not in annotations.get("argocd.argoproj.io/sync-options", ""):
                    errors.append(f"{directory}: PVC {name} lacks {PROTECT}")
            for image in containers(doc.get("spec")):
                last = image.rsplit("/", 1)[-1]
                if "@sha256:" not in image and (":" not in last or last.endswith(":latest")):
                    errors.append(f"{directory}: unpinned image {image}")


def check_hauler_manifest() -> None:
    result = subprocess.run(
        [sys.executable, str(ROOT / "scripts/gen_hauler_manifest.py"), "--check"], capture_output=True, text=True)
    if result.returncode:
        errors.append((result.stdout or result.stderr).strip().removeprefix("FAIL "))


check_files()
check_catalog()
check_encrypted()
check_rendered()
check_hauler_manifest()
for error in errors:
    print("FAIL", error)
print(f"{len(errors)} problem(s)")
sys.exit(1 if errors else 0)

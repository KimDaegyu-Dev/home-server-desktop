#!/usr/bin/env python3
"""Move the secrets that Vault Secrets Operator delivers into SOPS files in Git.

For each VaultStaticSecret under apps/ and infra/ this reads the Kubernetes Secret
that VSO made from it, writes it SOPS-encrypted to <directory>/secrets/
<namespace>.<name>.sops.yaml, lists it in <directory>/secret-generator.yaml (KSOPS)
and removes the VaultStaticSecret from its file. The Secret keeps its name, namespace
and keys, so nothing that uses it changes. Vault itself is not read or changed.

    python3 scripts/vault_to_sops.py            # show what would change
    python3 scripts/vault_to_sops.py --write    # do it (needs scripts/sops-setup.sh first)
    ... --only infra/cluster-credentials        # one directory at a time
    ... --secrets-json FILE                     # read `kubectl get secrets -A -o json` from a file

Text values are written under stringData so that `sops edit` shows them as they are;
values that are not UTF-8 text stay base64 under data. VSO's `_raw` key is left out.
Run from the K3s host, as a user whose kubectl can read Secrets.
"""
import argparse
import base64
import json
import shutil
import subprocess
import sys
from pathlib import Path

import yaml

ROOT = Path(__file__).resolve().parents[1]
GENERATOR = "secret-generator.yaml"
GENERATOR_HEAD = """# Written by scripts/vault_to_sops.py; add new *.sops.yaml files to `files`.
# Argo CD decrypts them with KSOPS while it renders this directory.
apiVersion: viaduct.ai/v1
kind: ksops
metadata:
  name: secret-generator
  annotations:
    config.kubernetes.io/function: |
      exec:
        path: ksops
files:
"""


class Loader(yaml.SafeLoader):
    pass


Loader.add_multi_constructor("!", lambda loader, suffix, node: None)


def split_documents(text: str) -> list[str]:
    parts, current = [], []
    for line in text.splitlines(keepends=True):
        if line.rstrip() == "---":
            parts.append("".join(current))
            current = []
        else:
            current.append(line)
    parts.append("".join(current))
    return parts


def parse(part: str):
    try:
        return yaml.load(part, Loader=Loader)
    except yaml.YAMLError:
        return None


def find_sources(only: str | None) -> dict[Path, list[tuple[str, str]]]:
    """Kustomization directory -> (namespace, destination Secret name) per VaultStaticSecret."""
    found: dict[Path, list[tuple[str, str]]] = {}
    for top in ("apps", "infra"):
        for kustomization in sorted((ROOT / top).glob("*/kustomization.yaml")):
            directory = kustomization.parent
            if only and directory.relative_to(ROOT).as_posix() != only.strip("/"):
                continue
            for path in sorted(directory.glob("*.yaml")):
                for part in split_documents(path.read_text(encoding="utf-8")):
                    doc = parse(part)
                    if isinstance(doc, dict) and doc.get("kind") == "VaultStaticSecret":
                        destination = doc["spec"]["destination"]["name"]
                        found.setdefault(directory, []).append((doc["metadata"]["namespace"], destination))
    return found


def live_secrets(dump: str | None) -> dict[tuple[str, str], dict]:
    if dump:
        items = json.loads(Path(dump).read_text(encoding="utf-8"))["items"]
    else:
        kubectl = ["kubectl"] if shutil.which("kubectl") else ["k3s", "kubectl"]
        result = subprocess.run([*kubectl, "get", "secrets", "--all-namespaces", "--output", "json"],
                                capture_output=True, text=True)
        if result.returncode:
            sys.exit(f"kubectl failed: {result.stderr.strip()}")
        items = json.loads(result.stdout)["items"]
    return {(item["metadata"]["namespace"], item["metadata"]["name"]): item for item in items}


def secret_manifest(secret: dict) -> str:
    text, binary = {}, {}
    for key, value in sorted((secret.get("data") or {}).items()):
        if key == "_raw":
            continue
        raw = base64.b64decode(value)
        try:
            decoded = raw.decode("utf-8")
        except UnicodeDecodeError:
            binary[key] = value
            continue
        if decoded.isprintable() or all(ch.isprintable() or ch in "\n\t" for ch in decoded):
            text[key] = decoded
        else:
            binary[key] = value
    manifest = {
        "apiVersion": "v1",
        "kind": "Secret",
        "metadata": {"name": secret["metadata"]["name"], "namespace": secret["metadata"]["namespace"]},
        "type": secret.get("type", "Opaque"),
    }
    if text:
        manifest["stringData"] = text
    if binary:
        manifest["data"] = binary
    return yaml.safe_dump(manifest, sort_keys=False, allow_unicode=True, default_flow_style=False)


def encrypt(manifest: str, target: Path) -> None:
    """The plain text goes to sops on stdin and never to a file."""
    result = subprocess.run(
        ["sops", "encrypt", "--filename-override", str(target), "--input-type", "yaml",
         "--output-type", "yaml", "/dev/stdin"],
        input=manifest, capture_output=True, text=True, cwd=ROOT)
    if result.returncode:
        sys.exit(f"sops failed for {target.relative_to(ROOT)}: {result.stderr.strip()}")
    target.parent.mkdir(exist_ok=True)
    target.write_text(result.stdout, encoding="utf-8")


def update_generator(directory: Path) -> None:
    files = sorted(path.relative_to(directory).as_posix() for path in (directory / "secrets").glob("*.sops.yaml"))
    (directory / GENERATOR).write_text(
        GENERATOR_HEAD + "".join(f"  - {name}\n" for name in files), encoding="utf-8")
    kustomization = directory / "kustomization.yaml"
    text = kustomization.read_text(encoding="utf-8")
    if "generators:" not in text:
        kustomization.write_text(text.rstrip("\n") + f"\ngenerators:\n  - {GENERATOR}\n", encoding="utf-8")


def remove_vault_objects(directory: Path, done: set[tuple[str, str]]) -> None:
    kustomization = directory / "kustomization.yaml"
    for path in sorted(directory.glob("*.yaml")):
        parts = split_documents(path.read_text(encoding="utf-8"))
        kept = []
        for part in parts:
            doc = parse(part)
            if (isinstance(doc, dict) and doc.get("kind") == "VaultStaticSecret"
                    and (doc["metadata"]["namespace"], doc["spec"]["destination"]["name"]) in done):
                continue
            kept.append(part)
        if len(kept) == len(parts):
            continue
        if any(isinstance(parse(part), dict) for part in kept):
            path.write_text("---\n".join(part for part in kept if part.strip()), encoding="utf-8")
        else:
            path.unlink()
            lines = kustomization.read_text(encoding="utf-8").splitlines(keepends=True)
            kustomization.write_text(
                "".join(line for line in lines if line.strip() != f"- {path.name}"), encoding="utf-8")


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--write", action="store_true")
    parser.add_argument("--only")
    parser.add_argument("--secrets-json")
    args = parser.parse_args()

    sources = find_sources(args.only)
    if not sources:
        print("No VaultStaticSecret found.")
        return 0
    if args.write and "AGE-RECIPIENT-NOT-SET" in (ROOT / ".sops.yaml").read_text(encoding="utf-8"):
        sys.exit("Run scripts/sops-setup.sh first: .sops.yaml has no recipient yet.")
    secrets = live_secrets(args.secrets_json)
    missing = 0
    for directory, wanted in sources.items():
        done: set[tuple[str, str]] = set()
        for namespace, name in wanted:
            target = directory / "secrets" / f"{namespace}.{name}.sops.yaml"
            secret = secrets.get((namespace, name))
            if secret is None:
                print(f"MISSING {namespace}/{name}: no such Secret in the cluster; its VaultStaticSecret stays")
                missing += 1
                continue
            keys = sorted(key for key in (secret.get("data") or {}) if key != "_raw")
            print(f"{'WRITE  ' if args.write else 'WOULD  '}{target.relative_to(ROOT)}  keys: {', '.join(keys)}")
            if args.write:
                encrypt(secret_manifest(secret), target)
                done.add((namespace, name))
        if args.write and done:
            update_generator(directory)
            remove_vault_objects(directory, done)
    if not args.write:
        print("Nothing was changed. Run again with --write.")
    return 1 if missing else 0


if __name__ == "__main__":
    sys.exit(main())

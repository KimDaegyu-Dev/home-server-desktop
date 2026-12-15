#!/usr/bin/env bash
set -euo pipefail
set +x

[[ $EUID -eq 0 ]] || { echo "Run inside Ubuntu with sudo." >&2; exit 1; }
command -v buildah >/dev/null 2>&1 || { echo "Buildah is required; Docker Engine is not used." >&2; exit 1; }

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
fastembed_version="$(awk -F '"' '$1 ~ /^fastembed:/ {print $2}' "${repo_root}/versions.yml")"
# shellcheck source=scripts/registry-lib.sh
source "${repo_root}/scripts/registry-lib.sh"
image="$(awk -F '"' '$1 ~ /^fastembed_image:/ {print $2}' "${repo_root}/versions.yml")"
[[ -n "${fastembed_version}" && -n "${image}" ]] || { echo "FastEmbed build versions are missing from versions.yml." >&2; exit 1; }

if registry_has "${image}"; then
  echo "Graphiti embedder image is already in the registry: ${image}"
  exit 0
fi

if ! buildah images --format '{{.Name}}:{{.Tag}}' | grep -Fxq "${image}"; then
  buildah bud --format docker \
    --build-arg "FASTEMBED_VERSION=${fastembed_version}" \
    -f "${repo_root}/images/graphiti-embedder/Dockerfile" \
    -t "${image}" "${repo_root}/images/graphiti-embedder"
else
  echo "Reusing the locally built Graphiti embedder image: ${image}"
fi

registry_push "${image}"
echo "Pushed ${image} to the registry."

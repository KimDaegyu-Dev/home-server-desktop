#!/usr/bin/env bash
set -euo pipefail
set +x

[[ $EUID -eq 0 ]] || { echo "Run inside Ubuntu with sudo." >&2; exit 1; }
command -v buildah >/dev/null 2>&1 || { echo "Buildah is required; Docker Engine is not used." >&2; exit 1; }

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
versions_file="${repo_root}/versions.yml"
agent_browser_version="$(awk -F '"' '$1 ~ /^agent_browser:/ {print $2}' "${versions_file}")"
agent_browser_sha="$(awk -F '"' '$1 ~ /^agent_browser_linux_amd64_sha256:/ {print $2}' "${versions_file}")"
supergateway_version="$(awk -F '"' '$1 ~ /^supergateway:/ {print $2}' "${versions_file}")"
supergateway_sha="$(awk -F '"' '$1 ~ /^supergateway_linux_amd64_sha256:/ {print $2}' "${versions_file}")"
[[ -n "${agent_browser_version}" && -n "${agent_browser_sha}" && -n "${supergateway_version}" && -n "${supergateway_sha}" ]] || { echo "Agent Browser build versions are missing from versions.yml." >&2; exit 1; }

# shellcheck source=scripts/registry-lib.sh
source "${repo_root}/scripts/registry-lib.sh"
image="localhost/home-server/agent-browser:${agent_browser_version}-supergateway-${supergateway_version}"
if registry_has "${image}"; then
  echo "Agent Browser image is already in the registry: ${image}"
  exit 0
fi

if ! buildah images --format '{{.Name}}:{{.Tag}}' | grep -Fxq "${image}"; then
  buildah bud --format docker \
    --build-arg "AGENT_BROWSER_VERSION=${agent_browser_version}" \
    --build-arg "AGENT_BROWSER_SHA256=${agent_browser_sha}" \
    --build-arg "SUPERGATEWAY_VERSION=${supergateway_version}" \
    --build-arg "SUPERGATEWAY_SHA256=${supergateway_sha}" \
    -f "${repo_root}/images/agent-browser/Dockerfile" \
    -t "${image}" "${repo_root}/images/agent-browser"
else
  echo "Reusing the locally built Agent Browser image: ${image}"
fi

registry_push "${image}"
echo "Pushed ${image} to the registry."

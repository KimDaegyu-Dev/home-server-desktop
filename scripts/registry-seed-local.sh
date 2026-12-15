#!/usr/bin/env bash
# One-time move to the registry: push every localhost/home-server/* image that K3s
# already holds (imported by the old build scripts, or built in another repository)
# to zot, so a Pod that starts after the K3s image cache is emptied can still pull it.
# Changes nothing in K3s besides a temporary tag per image.
set -euo pipefail

[[ $EUID -eq 0 ]] || { echo "Run with sudo." >&2; exit 2; }
command -v k3s >/dev/null 2>&1 || { echo "Run on the K3s host." >&2; exit 1; }
registry="${REGISTRY_ADDRESS:-127.0.0.1:5000}"
curl -fsS -o /dev/null "http://${registry}/v2/" || { echo "The registry at ${registry} does not answer: systemctl status zot" >&2; exit 1; }

fail=0
while IFS= read -r image; do
  [[ -n "${image}" ]] || continue
  target="${registry}/${image#localhost/}"
  k3s ctr -n k8s.io images tag --force "${image}" "${target}" >/dev/null
  if k3s ctr -n k8s.io images push --plain-http "${target}" >/dev/null; then
    echo "OK    ${image}"
  else
    echo "FAIL  ${image}"
    fail=1
  fi
  k3s ctr -n k8s.io images rm "${target}" >/dev/null
done < <(k3s ctr -n k8s.io images list -q | grep '^localhost/home-server/' | grep -v '@sha256:' | sort -u)
exit "${fail}"

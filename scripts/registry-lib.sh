#!/usr/bin/env bash
# Sourced by scripts/build-*.sh: the images built here go to the zot registry on
# this host, from where K3s pulls them (files/etc/rancher/k3s/registries.yaml).
# An image named localhost/home-server/<name>:<tag> is stored as home-server/<name>:<tag>.

REGISTRY_ADDRESS="${REGISTRY_ADDRESS:-127.0.0.1:5000}"

registry_path() {
  local image="$1"
  [[ "${image}" == localhost/* ]] || { echo "Not a locally built image: ${image}" >&2; return 1; }
  printf '%s' "${image#localhost/}"
}

registry_has() {
  local path
  path="$(registry_path "$1")" || return 1
  curl -fsS -o /dev/null \
    -H 'Accept: application/vnd.oci.image.manifest.v1+json, application/vnd.oci.image.index.v1+json, application/vnd.docker.distribution.manifest.v2+json, application/vnd.docker.distribution.manifest.list.v2+json' \
    "http://${REGISTRY_ADDRESS}/v2/${path%:*}/manifests/${path##*:}" 2>/dev/null
}

registry_push() {
  local path
  path="$(registry_path "$1")" || return 1
  curl -fsS -o /dev/null "http://${REGISTRY_ADDRESS}/v2/" || {
    echo "The registry at ${REGISTRY_ADDRESS} does not answer: run ansible/playbooks/install-registry.yml." >&2
    return 1
  }
  buildah push --tls-verify=false "$1" "docker://${REGISTRY_ADDRESS}/${path}"
  registry_has "$1" || { echo "The registry did not store ${path}." >&2; return 1; }
}

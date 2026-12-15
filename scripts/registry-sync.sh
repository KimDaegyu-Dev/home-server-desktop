#!/usr/bin/env bash
# Fetch everything in hauler/manifest.yaml into the Hauler store and copy it to the
# zot registry on this host. Rerunnable: content already there is skipped.
#   sudo bash scripts/registry-sync.sh                 # fill zot
#   sudo bash scripts/registry-sync.sh --haul /mnt/d   # also write haul-<date>.tar.zst there
set -euo pipefail

[[ $EUID -eq 0 ]] || { echo "Run with sudo." >&2; exit 2; }
repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
registry="${REGISTRY_ADDRESS:-127.0.0.1:5000}"
store="${HAULER_STORE:-/var/lib/home-server-desktop/hauler/store}"
haul_dir=""
while (($#)); do
  case "$1" in
    --haul)
      [[ $# -ge 2 ]] || { echo "--haul requires a directory." >&2; exit 2; }
      haul_dir="$2"
      shift 2
      ;;
    *)
      echo "Usage: $0 [--haul DIRECTORY]" >&2
      exit 2
      ;;
  esac
done

command -v hauler >/dev/null 2>&1 || { echo "Hauler is missing: run ansible/playbooks/install-registry.yml." >&2; exit 1; }
curl -fsS -o /dev/null "http://${registry}/v2/" || { echo "The registry at ${registry} does not answer: systemctl status zot" >&2; exit 1; }
[[ -z "${haul_dir}" || -d "${haul_dir}" ]] || { echo "No such directory: ${haul_dir}" >&2; exit 1; }
python3 "${repo_root}/scripts/gen_hauler_manifest.py" --check

# Hauler unpacks into a temporary directory about as large as the content.
export HAULER_TEMP_DIR="${store%/*}/tmp"
mkdir -p "${HAULER_TEMP_DIR}"
trap 'rm -rf "${HAULER_TEMP_DIR}"' EXIT

hauler store sync --store "${store}" --filename "${repo_root}/hauler/manifest.yaml"
hauler store copy --store "${store}" --plain-http "registry://${registry}"
if [[ -n "${haul_dir}" ]]; then
  haul="${haul_dir%/}/haul-$(date +%Y%m%d).tar.zst"
  hauler store save --store "${store}" --filename "${haul}"
  echo "Wrote ${haul}"
fi
echo "The registry at ${registry} holds hauler/manifest.yaml."

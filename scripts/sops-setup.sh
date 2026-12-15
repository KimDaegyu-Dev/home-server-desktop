#!/usr/bin/env bash
# Prepare SOPS on this machine. Rerunnable; run it without sudo.
#   bash scripts/sops-setup.sh            # age key, .sops.yaml recipient, readable git diff
#   bash scripts/sops-setup.sh --cluster  # also give Argo CD the key (Secret argocd/sops-age)
# The age key (~/.config/sops/age/keys.txt) is the one thing that is not in Git:
# keep a copy in a password manager. Without it no secret here can be read.
set -euo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
key_file="${SOPS_AGE_KEY_FILE:-${XDG_CONFIG_HOME:-${HOME}/.config}/sops/age/keys.txt}"
placeholder="AGE-RECIPIENT-NOT-SET"
cluster="false"
case "${1:-}" in
  "") ;;
  --cluster) cluster="true" ;;
  *) echo "Usage: $0 [--cluster]" >&2; exit 2 ;;
esac

[[ $EUID -ne 0 ]] || { echo "Run without sudo: the key belongs to your user." >&2; exit 2; }
for tool in sops age-keygen git; do
  command -v "${tool}" >/dev/null 2>&1 || { echo "${tool} is required." >&2; exit 1; }
done

if [[ -s "${key_file}" ]]; then
  echo "Using the age key at ${key_file}"
else
  (umask 077; mkdir -p "$(dirname "${key_file}")"; age-keygen -o "${key_file}" 2>/dev/null)
  echo "Created a new age key at ${key_file}. Copy it to a password manager now."
fi
chmod 600 "${key_file}"
recipient="$(age-keygen -y "${key_file}" | head -n 1)"
[[ "${recipient}" == age1* ]] || { echo "Cannot read a public key from ${key_file}." >&2; exit 1; }

config="${repo_root}/.sops.yaml"
if grep -q "${placeholder}" "${config}"; then
  sed -i "s/${placeholder}/${recipient}/" "${config}"
  echo "Wrote the recipient ${recipient} to .sops.yaml: commit that change."
elif grep -q "${recipient}" "${config}"; then
  echo ".sops.yaml already names this key."
else
  echo "This key (${recipient}) is not a recipient in .sops.yaml." >&2
  echo "Copy the right key to ${key_file}, or add this recipient to .sops.yaml and run: sops updatekeys <file>" >&2
  exit 1
fi

git -C "${repo_root}" config diff.sopsdiffer.textconv "sops decrypt"
echo "git diff now shows decrypted values of *.sops.yaml on this machine."

if [[ "${cluster}" == "true" ]]; then
  export KUBECONFIG="${KUBECONFIG:-${HOME}/.kube/config}"
  if command -v kubectl >/dev/null 2>&1; then kubectl=(kubectl); else kubectl=(k3s kubectl); fi
  "${kubectl[@]}" create secret generic sops-age --namespace argocd \
    --from-file=keys.txt="${key_file}" --dry-run=client --output yaml |
    "${kubectl[@]}" apply --filename - >/dev/null
  echo "Argo CD can decrypt with this key (Secret argocd/sops-age)."
fi

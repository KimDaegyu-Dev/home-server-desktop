#!/usr/bin/env bash
# Register Authentik as an OIDC client of tsidp and store the client in Vault.
#
# tsidp grants client registration to requests from its own loopback listener
# (TSIDP_LOCAL_PORT), so this script reaches it with kubectl port-forward. The
# client ID and secret go to kv/authentik/tsidp-client, which VSO syncs into the
# authentik namespace. The secret is never printed.
set -euo pipefail

init_file=""
while [[ $# -gt 0 ]]; do
  case "$1" in
    --token-file)
      [[ $# -ge 2 ]] || { echo "--token-file requires a path." >&2; exit 2; }
      init_file="$2"
      shift 2
      ;;
    *)
      echo "Usage: $0 [--token-file PATH]" >&2
      exit 2
      ;;
  esac
done

if ! command -v k3s >/dev/null 2>&1 || ! command -v curl >/dev/null 2>&1; then
  echo "Run this script inside the configured Ubuntu host with K3s and curl installed." >&2
  exit 1
fi

redirect_uri="https://authentik.tail5389e9.ts.net/source/oauth/callback/tailscale/"
local_port=18080

k3s kubectl -n tailscale rollout status deployment/tsidp --timeout=120s >/dev/null

token_file=""
client_file=""
pod_token=""
pod_client=""
pf_pid=""
cleanup() {
  [[ -n "${pf_pid}" ]] && kill "${pf_pid}" >/dev/null 2>&1 || true
  local remote_files=() local_files=()
  [[ -n "${pod_client}" ]] && remote_files+=("${pod_client}")
  [[ -n "${pod_token}" ]] && remote_files+=("${pod_token}")
  if ((${#remote_files[@]})); then
    k3s kubectl exec -n vault vault-0 -- rm -f "${remote_files[@]}" >/dev/null 2>&1 || true
  fi
  [[ -n "${client_file}" ]] && local_files+=("${client_file}")
  [[ -n "${token_file}" ]] && local_files+=("${token_file}")
  ((${#local_files[@]})) && rm -f "${local_files[@]}"
  return 0
}
trap cleanup EXIT

token_file="$(mktemp /dev/shm/vault-admin-token-tsidp.XXXXXX)"
chmod 0600 "${token_file}"
if [[ -n "${init_file}" ]]; then
  if [[ ! -r "${init_file}" ]]; then
    echo "Vault init file is not readable: ${init_file}" >&2
    exit 1
  fi
  python3 -c 'import json,sys; value=json.load(open(sys.argv[1])).get("root_token"); assert isinstance(value,str) and value; print(value,end="")' "${init_file}" >"${token_file}"
else
  read -r -s -p "Vault admin token (input hidden): " VAULT_TOKEN
  echo
  printf '%s' "${VAULT_TOKEN}" >"${token_file}"
  unset VAULT_TOKEN
fi
pod_token="/tmp/vault-admin-token-tsidp-$(date +%s)-$$"
k3s kubectl cp "${token_file}" "vault/vault-0:${pod_token}"
vault_cmd() {
  k3s kubectl exec -n vault vault-0 -- sh -c 'token_file="$1"; shift; export VAULT_TOKEN="$(cat "$token_file")" VAULT_ADDR=http://127.0.0.1:8200; exec vault "$@"' sh "${pod_token}" "$@"
}

if vault_cmd kv metadata get -mount=kv authentik/tsidp-client >/dev/null 2>&1; then
  echo "kv/authentik/tsidp-client already exists; refusing to register a second client." >&2
  echo "Delete the old client in tsidp and that Vault path first if you mean to replace it." >&2
  exit 1
fi

k3s kubectl -n tailscale port-forward deployment/tsidp "${local_port}:8080" >/dev/null 2>&1 &
pf_pid=$!
for _ in $(seq 1 30); do
  curl -fsS -o /dev/null "http://127.0.0.1:${local_port}/.well-known/openid-configuration" 2>/dev/null && break
  sleep 1
done

client_file="$(mktemp /dev/shm/tsidp-client.XXXXXX.json)"
chmod 0600 "${client_file}"
request="$(python3 -c 'import json,sys; print(json.dumps({"client_name":"Authentik","redirect_uris":[sys.argv[1]],"grant_types":["authorization_code"],"response_types":["code"],"token_endpoint_auth_method":"client_secret_basic","scope":"openid email profile"}))' "${redirect_uri}")"
curl -fsS -X POST -H 'Content-Type: application/json' --data "${request}" \
  "http://127.0.0.1:${local_port}/register" |
  python3 -c 'import json,sys; d=json.load(sys.stdin); assert d.get("client_id") and d.get("client_secret"), "tsidp returned no client"; json.dump({"client_id":d["client_id"],"client_secret":d["client_secret"]},open(sys.argv[1],"w"))' "${client_file}"

pod_client="/tmp/tsidp-client-$(date +%s)-$$.json"
k3s kubectl cp "${client_file}" "vault/vault-0:${pod_client}"
vault_cmd kv put -mount=kv authentik/tsidp-client "@${pod_client}" >/dev/null

echo "Registered Authentik with tsidp and stored the client in kv/authentik/tsidp-client."
echo "VSO syncs it into authentik/authentik-tsidp-client and restarts Authentik."

#!/usr/bin/env bash
# Give every service that calls the local LLMs its own LiteLLM virtual key.
#
# For each entry in SERVICES the script reuses the key already stored in Vault
# (or creates one), sets its alias to the service name, opens it to every model
# and tags it `service:<name>` so LiteLLM usage and Langfuse traces can be split
# per service. It then patches the key into the service's Vault path without
# touching the path's other fields. It also copies the Langfuse project keys
# into kv/ai/litellm so LiteLLM's Langfuse callback can authenticate.
#
# Usage: sudo bash scripts/litellm-service-keys.sh [--token-file /home/eorbr/vault-init.json] [service ...]
#   --token-file reads root_token from the Vault init file instead of prompting.
#   With no arguments every service in SERVICES is processed. Re-running is safe.
# To add a service, add one line to SERVICES and wire a VaultStaticSecret that
# reads <vault path>/<field> into the service's pod.
set -euo pipefail
set +x

# name|vault path|field|namespace:serviceaccount (only for services whose Vault
# role and policy this script owns; leave empty when another bootstrap owns them)
SERVICES=(
  "graphiti|mcp/graphiti|OPENAI_API_KEY|"
  "watch-skill|ai/watch-skill|WATCHSKILL_CUSTOM_API_KEY|"
  "snowball|ai/snowball-runner|LITELLM_API_KEY|snowball:snowball-vault-auth"
  "graphify|ai/graphify|OPENAI_API_KEY|graphify:graphify-vault-auth"
  "comfyui-studio|ai/comfyui-studio|LITELLM_API_KEY|comfyui-studio:comfyui-studio-vault-auth"
)
# VaultStaticSecrets to force-sync afterwards (namespace/name); missing ones are skipped.
SYNC_REFS=(
  litellm/litellm
  graphiti/graphiti-credentials
  watch-skill/watch-skill-credentials
  snowball/snowball-runner-claude
  graphify/graphify-litellm
  comfyui-studio/comfyui-studio-litellm
)

[[ $EUID -eq 0 ]] || { echo "Run inside Ubuntu with sudo." >&2; exit 1; }
command -v k3s >/dev/null 2>&1 || { echo "Run on the configured K3s host." >&2; exit 1; }

init_file=""
selected=()
while (($#)); do
  case "$1" in
    --token-file)
      [[ $# -ge 2 ]] || { echo "--token-file requires a path." >&2; exit 2; }
      init_file="$2"
      shift 2
      ;;
    -*) echo "Usage: $0 [--token-file PATH] [service ...]" >&2; exit 2 ;;
    *) selected+=("$1"); shift ;;
  esac
done
tmp="$(mktemp -d /dev/shm/litellm-service-keys.XXXXXX)"
chmod 0700 "$tmp"
stamp="$(date +%s)-$$"
pod_token="/tmp/lsk-token-$stamp"
pod_file="/tmp/lsk-file-$stamp"
# A Vault change to kv/ai/litellm restarts LiteLLM; wait so the pod we use is the live one.
k3s kubectl -n litellm rollout status deployment/litellm --timeout=300s >/dev/null
litellm_pod="$(k3s kubectl -n litellm get pod -l app.kubernetes.io/name=litellm --field-selector=status.phase=Running -o jsonpath='{.items[0].metadata.name}')"
cleanup() {
  k3s kubectl exec -n vault vault-0 -- rm -f "$pod_token" "$pod_file" >/dev/null 2>&1 || true
  k3s kubectl exec -n litellm "$litellm_pod" -c litellm -- rm -f "$pod_file" /tmp/lsk-keys.py >/dev/null 2>&1 || true
  rm -rf "$tmp"
  unset VAULT_TOKEN
}
trap cleanup EXIT

if [[ -n "$init_file" ]]; then
  [[ -r "$init_file" ]] || { echo "Cannot read Vault token file." >&2; exit 1; }
  python3 -c 'import json,sys; t=json.load(open(sys.argv[1])).get("root_token"); assert t; print(t,end="")' "$init_file" >"$tmp/token"
else
  read -r -s -p "Vault admin token (hidden): " VAULT_TOKEN
  echo
  printf '%s' "$VAULT_TOKEN" >"$tmp/token"
  unset VAULT_TOKEN
fi
chmod 0600 "$tmp/token"
k3s kubectl cp "$tmp/token" "vault/vault-0:$pod_token" >/dev/null

vault_cmd() {
  k3s kubectl exec -n vault vault-0 -- sh -c 'token_file="$1"; shift; export VAULT_TOKEN="$(cat "$token_file")" VAULT_ADDR=http://127.0.0.1:8200; exec vault "$@"' sh "$pod_token" "$@"
}
# Write a local file into Vault: put for a new path, patch for an existing one.
vault_merge() {
  local path="$1" file="$2"
  k3s kubectl cp "$file" "vault/vault-0:$pod_file" >/dev/null
  if vault_cmd kv get -mount=kv "$path" >/dev/null 2>&1; then
    vault_cmd kv patch -mount=kv "$path" "@$pod_file" >/dev/null
  else
    vault_cmd kv put -mount=kv "$path" "@$pod_file" >/dev/null
  fi
  k3s kubectl exec -n vault vault-0 -- rm -f "$pod_file" >/dev/null
}

status="$(vault_cmd status -format=json 2>/dev/null || true)"
if [[ -z "$status" ]] || ! grep -q '"initialized"[[:space:]]*:[[:space:]]*true' <<<"$status" || grep -q '"sealed"[[:space:]]*:[[:space:]]*true' <<<"$status"; then
  echo "Vault must be initialized and unsealed." >&2
  exit 1
fi
unset status

# Runs inside the LiteLLM pod. Reads {"alias", "existing"} from a file and prints
# the key to use: the existing one updated, or a new one (replacing a key with
# the same alias whose value Vault no longer holds).
cat >"$tmp/lsk-keys.py" <<'PY'
import json, os, sys, urllib.error, urllib.request
master = os.environ.get("PROXY_MASTER_KEY") or os.environ.get("LITELLM_MASTER_KEY")
if not master:
    raise SystemExit("LiteLLM master key is not present in the pod environment.")
req = json.load(open(sys.argv[1], encoding="utf-8"))
os.remove(sys.argv[1])
alias, existing = req["alias"], req.get("existing") or ""

def call(path, body=None):
    request = urllib.request.Request(
        "http://127.0.0.1:4000" + path,
        data=None if body is None else json.dumps(body).encode(),
        headers={"Authorization": "Bearer " + master, "Content-Type": "application/json"},
        method="GET" if body is None else "POST",
    )
    with urllib.request.urlopen(request, timeout=30) as response:
        return json.load(response)

settings = {
    "key_alias": alias,
    "models": ["all-proxy-models"],
    "metadata": {"service": alias, "tags": ["service:" + alias]},
}
key = ""
if existing.startswith("sk-"):
    try:
        call("/key/info?key=" + urllib.request.quote(existing))
        call("/key/update", dict(settings, key=existing))
        key = existing
    except urllib.error.HTTPError:
        key = ""
if not key:
    same, page = [], 1
    while True:  # /key/list caps size at 100, so page through it
        listing = call("/key/list?return_full_object=true&size=100&page=%d" % page)
        same += [k for k in listing.get("keys", []) if isinstance(k, dict) and k.get("key_alias") == alias]
        if page >= int(listing.get("total_pages") or 1):
            break
        page += 1
    if same:
        # Vault lost the value, so nobody can read this key from Vault any more;
        # replace it instead of keeping two keys with the same alias.
        call("/key/delete", {"keys": [k["token"] for k in same]})
        print("replaced the unrecoverable key aliased " + alias, file=sys.stderr)
    key = call("/key/generate", dict(settings, duration=None, allowed_routes=["llm_api_routes"])).get("key", "")
if not isinstance(key, str) or not key.startswith("sk-"):
    raise SystemExit("LiteLLM did not return a valid virtual key for " + alias)
print(key, end="")
PY
k3s kubectl cp "$tmp/lsk-keys.py" "litellm/$litellm_pod:/tmp/lsk-keys.py" -c litellm >/dev/null

for entry in "${SERVICES[@]}"; do
  IFS='|' read -r name path field binding <<<"$entry"
  if ((${#selected[@]})) && [[ " ${selected[*]} " != *" $name "* ]]; then continue; fi

  : >"$tmp/existing"
  vault_cmd kv get -mount=kv -field="$field" "$path" >"$tmp/existing" 2>/dev/null || : >"$tmp/existing"
  python3 - "$name" "$tmp/existing" "$tmp/request.json" <<'PY'
import json, sys
existing = open(sys.argv[2], encoding="utf-8").read().strip()
json.dump({"alias": sys.argv[1], "existing": existing}, open(sys.argv[3], "w", encoding="utf-8"))
PY
  chmod 0600 "$tmp/request.json"
  k3s kubectl cp "$tmp/request.json" "litellm/$litellm_pod:$pod_file" -c litellm >/dev/null
  k3s kubectl exec -n litellm "$litellm_pod" -c litellm -- python3 /tmp/lsk-keys.py "$pod_file" >"$tmp/key"
  python3 - "$field" "$tmp/key" "$tmp/payload.json" <<'PY'
import json, sys
key = open(sys.argv[2], encoding="utf-8").read().strip()
if not key.startswith("sk-"):
    raise SystemExit("Invalid key returned.")
json.dump({sys.argv[1]: key}, open(sys.argv[3], "w", encoding="utf-8"))
PY
  chmod 0600 "$tmp/payload.json"
  vault_merge "$path" "$tmp/payload.json"
  rm -f "$tmp/key" "$tmp/payload.json" "$tmp/existing" "$tmp/request.json"

  if [[ -n "$binding" ]]; then
    namespace="${binding%%:*}"
    account="${binding#*:}"
    printf 'path "kv/data/%s" { capabilities = ["read"] }\n' "$path" >"$tmp/policy.hcl"
    k3s kubectl cp "$tmp/policy.hcl" "vault/vault-0:$pod_file" >/dev/null
    vault_cmd policy write "${name}-vso" "$pod_file" >/dev/null
    vault_cmd write "auth/kubernetes/role/${name}-vso" \
      bound_service_account_names="$account" \
      bound_service_account_namespaces="$namespace" \
      audience=vault token_policies="${name}-vso" token_ttl=1h >/dev/null
  fi
  echo "LiteLLM key for $name stored in kv/$path ($field)."
done

# Langfuse project keys for LiteLLM's Langfuse callback (kept in kv/ai/litellm,
# which LiteLLM already reads, so its Vault policy does not change).
if vault_cmd kv get -format=json -mount=kv ai/langfuse-exporter >"$tmp/exporter.json" 2>/dev/null; then
  python3 - "$tmp/exporter.json" "$tmp/langfuse.json" <<'PY'
import json, sys
data = json.load(open(sys.argv[1], encoding="utf-8"))["data"]["data"]
public, secret = data.get("publicKey", ""), data.get("secretKey", "")
if not (public.startswith("pk-lf-") and secret.startswith("sk-lf-")):
    raise SystemExit("kv/ai/langfuse-exporter does not hold Langfuse project keys; run bootstrap-ai-vault.sh --langfuse-project-keys first.")
json.dump({"LANGFUSE_PUBLIC_KEY": public, "LANGFUSE_SECRET_KEY": secret}, open(sys.argv[2], "w", encoding="utf-8"))
PY
  chmod 0600 "$tmp/langfuse.json"
  vault_merge ai/litellm "$tmp/langfuse.json"
  rm -f "$tmp/exporter.json" "$tmp/langfuse.json"
  echo "Langfuse project keys copied into kv/ai/litellm."
else
  echo "kv/ai/langfuse-exporter is missing; LiteLLM's Langfuse callback has no keys yet." >&2
fi

for ref in "${SYNC_REFS[@]}"; do
  namespace="${ref%%/*}"
  name="${ref#*/}"
  k3s kubectl -n "$namespace" get vaultstaticsecret "$name" >/dev/null 2>&1 || continue
  k3s kubectl -n "$namespace" annotate vaultstaticsecret "$name" "force-sync=$(date +%s)" --overwrite >/dev/null
done
echo "Done. Values were not printed."

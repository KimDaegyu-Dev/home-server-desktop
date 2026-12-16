#!/usr/bin/env bash
# Snowball 실행기가 읽을 Vault 정책과 역할을 만들고, 원하면 Claude 토큰을 kv/ai/snowball-runner에 넣는다.
# 클러스터 실행기는 LiteLLM 키(LITELLM_API_KEY)로 로컬 모델을 쓴다. Claude 토큰은 없어도 된다. 물으면 Enter로 건너뛴다.
# 정책은 kv/ai/snowball-runner와 watch-skill의 토큰(kv/mcp/watch-skill)을 읽게 한다.
# 쓰는 법: sudo bash scripts/bootstrap-snowball-vault.sh [--init-json <vault operator init의 JSON 파일>]
#   --init-json을 주면 관리자 토큰을 묻지 않고 그 파일의 root_token을 쓰고, Claude 토큰도 묻지 않는다(저장된 것을 그대로 둔다).
#   예: sudo bash scripts/bootstrap-snowball-vault.sh --init-json /home/eorbr/vault-init.json
set -euo pipefail

init_json=""
if [[ "${1:-}" == "--init-json" ]]; then
  init_json="${2:-}"
  [[ -f "$init_json" ]] || { echo "No such file: $init_json" >&2; exit 1; }
fi
set +x

[[ $EUID -eq 0 ]] || { echo "Run inside Ubuntu with sudo." >&2; exit 1; }
command -v k3s >/dev/null 2>&1 || { echo "Run on the configured K3s host." >&2; exit 1; }

tmp="$(mktemp -d /dev/shm/home-server-snowball.XXXXXX)"
chmod 0700 "$tmp"
pod_token="/tmp/snowball-token-$(date +%s)-$$"
pod_policy="/tmp/snowball-policy-$(date +%s)-$$.hcl"
pod_payload="/tmp/snowball-payload-$(date +%s)-$$.json"
cleanup() {
  k3s kubectl exec -n vault vault-0 -- rm -f "$pod_token" "$pod_policy" "$pod_payload" >/dev/null 2>&1 || true
  rm -rf "$tmp"
  unset VAULT_TOKEN CLAUDE_TOKEN
}
trap cleanup EXIT

if [[ -n "$init_json" ]]; then
  # 토큰을 화면이나 명령줄에 내지 않고 바로 임시 파일로 옮긴다.
  python3 - "$init_json" "$tmp/token" <<'PY'
import json, sys
token = json.load(open(sys.argv[1])).get("root_token")
if not isinstance(token, str) or not token.strip():
    raise SystemExit("The file has no root_token.")
open(sys.argv[2], "w").write(token.strip())
PY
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

vault_status="$(vault_cmd status -format=json 2>/dev/null || true)"
if [[ -z "$vault_status" ]] || ! grep -q '"initialized"[[:space:]]*:[[:space:]]*true' <<<"$vault_status" || grep -q '"sealed"[[:space:]]*:[[:space:]]*true' <<<"$vault_status"; then
  echo "Vault must be initialized and unsealed." >&2
  exit 1
fi
unset vault_status

have_existing=0
have_path=0
if vault_cmd kv get -format=json -mount=kv ai/snowball-runner >"$tmp/current.json" 2>/dev/null; then
  have_path=1
  python3 - "$tmp/current.json" <<'PY' && have_existing=1
import json, sys
with open(sys.argv[1]) as f: token = json.load(f)["data"]["data"].get("CLAUDE_CODE_OAUTH_TOKEN")
raise SystemExit(0 if isinstance(token, str) and len(token) >= 40 else 1)
PY
fi

if [[ -n "$init_json" ]]; then
  CLAUDE_TOKEN=""
elif [[ "$have_existing" == 1 ]]; then
  read -r -s -p "Claude token from 'claude setup-token' (hidden, Enter keeps the stored one): " CLAUDE_TOKEN
else
  read -r -s -p "Claude token from 'claude setup-token' (hidden, Enter skips; the cluster runner uses LiteLLM): " CLAUDE_TOKEN
fi
echo
printf '%s' "$CLAUDE_TOKEN" >"$tmp/claude-token"
unset CLAUDE_TOKEN
chmod 0600 "$tmp/claude-token"

if [[ -s "$tmp/claude-token" ]]; then
  python3 - "$tmp/claude-token" "$tmp/payload.json" <<'PY'
import json, sys
token = open(sys.argv[1]).read().strip()
if len(token) < 40 or any(ch.isspace() for ch in token):
    raise SystemExit("That does not look like a Claude token; nothing was stored.")
with open(sys.argv[2], "w") as f: json.dump({"CLAUDE_CODE_OAUTH_TOKEN": token}, f)
PY
  chmod 0600 "$tmp/payload.json"
  k3s kubectl cp "$tmp/payload.json" "vault/vault-0:$pod_payload" >/dev/null
  # patch는 같은 자리의 다른 키(LITELLM_API_KEY)를 지키고 토큰만 바꾼다. put은 자리 전체를 갈아 끼운다.
  if [[ "$have_path" == 1 ]]; then
    vault_cmd kv patch -mount=kv ai/snowball-runner "@$pod_payload" >/dev/null
  else
    vault_cmd kv put -mount=kv ai/snowball-runner "@$pod_payload" >/dev/null
  fi
  stored_token=1
fi

cat >"$tmp/policy.hcl" <<'POLICY'
path "kv/data/ai/snowball-runner" { capabilities = ["read"] }
# 소화하기 전에 찾아 모으는 실행기가 watch-skill MCP에 붙을 때 쓰는 토큰. watch-skill이 쓰는 것과 같은 값이다.
path "kv/data/mcp/watch-skill" { capabilities = ["read"] }
POLICY
chmod 0600 "$tmp/policy.hcl"
k3s kubectl cp "$tmp/policy.hcl" "vault/vault-0:$pod_policy" >/dev/null
vault_cmd policy write snowball-vso "$pod_policy" >/dev/null
vault_cmd write auth/kubernetes/role/snowball-vso \
  bound_service_account_names=snowball-vault-auth \
  bound_service_account_namespaces=snowball \
  audience=vault token_policies=snowball-vso token_ttl=1h >/dev/null

if k3s kubectl -n snowball get vaultstaticsecret snowball-runner-claude >/dev/null 2>&1; then
  k3s kubectl -n snowball annotate vaultstaticsecret snowball-runner-claude "force-sync=$(date +%s)" --overwrite >/dev/null
  ready=""
  for _ in {1..60}; do
    ready="$(k3s kubectl -n snowball get vaultstaticsecret snowball-runner-claude -o 'jsonpath={.status.conditions[?(@.type=="Ready")].status}' 2>/dev/null || true)"
    if [[ "$ready" == "True" ]] && k3s kubectl -n snowball get secret snowball-runner-claude >/dev/null 2>&1; then break; fi
    sleep 2
  done
  if [[ "${ready:-}" != "True" ]]; then
    echo "The policy was written, but snowball/snowball-runner-claude did not become Ready." >&2
    exit 1
  fi
  # 실행기는 토큰을 시작할 때 한 번 읽는다. 새 토큰으로 다시 띄운다.
  k3s kubectl -n snowball rollout restart deployment/snowball-runner >/dev/null 2>&1 || true
fi

# watch-skill 토큰은 정책이 생긴 뒤에야 읽힌다. 기다리지 않고 바로 다시 읽게 한다.
k3s kubectl -n snowball annotate vaultstaticsecret snowball-runner-watch-skill "force-sync=$(date +%s)" --overwrite >/dev/null 2>&1 || true

if [[ "${stored_token:-0}" == 1 ]]; then
  echo "Stored the Snowball runner's Claude token in kv/ai/snowball-runner. The value was not printed."
else
  echo "Left kv/ai/snowball-runner unchanged."
fi
echo "Updated the snowball-vso policy (kv/ai/snowball-runner, kv/mcp/watch-skill)."
echo "Check the runner with: sudo k3s kubectl -n snowball logs deployment/snowball-runner --tail=5"

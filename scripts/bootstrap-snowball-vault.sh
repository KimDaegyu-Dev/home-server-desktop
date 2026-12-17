#!/usr/bin/env bash
# Snowball 실행기가 읽을 Vault 정책과 역할을 만들고, Claude 계정과 GPU Control 토큰을 kv/ai/snowball-runner에 넣거나 뺀다.
# 정책은 kv/ai/snowball-runner와 watch-skill의 토큰(kv/mcp/watch-skill)을 읽게 한다.
# 쓰는 법: sudo bash scripts/bootstrap-snowball-vault.sh [--init-json <파일>] [--account <계정>]... [--remove-account <계정>]... [--gpu-control-token-file <파일>]
#   계정은 plan:<이름>(구독. 값은 claude setup-token이 준 토큰)이나 api:<이름>(API 키)이다. 이름은 소문자, 숫자, 밑줄로 짓는다.
#   --account는 여러 번 줄 수 있고, 계정마다 값을 숨겨서 묻는다. 같은 계정을 다시 주면 값을 바꾼다.
#   예: sudo bash scripts/bootstrap-snowball-vault.sh --account plan:main --account plan:work --account api:main
#   --gpu-control-token-file은 그림과 영상을 만들 때 쓰는 GPU Control 토큰 파일이다. 값은 화면에 내지 않고 GPU_CONTROL_TOKEN으로 넣는다.
#   --init-json을 주면 관리자 토큰을 묻지 않고 vault operator init의 JSON 파일에 있는 root_token을 쓴다.
set -euo pipefail

usage() { echo "Usage: $0 [--init-json FILE] [--account plan:NAME|api:NAME]... [--remove-account plan:NAME|api:NAME]... [--gpu-control-token-file FILE]" >&2; exit 1; }

init_json=""
gpu_token_file=""
accounts=()
removed=()
while [[ $# -gt 0 ]]; do
  [[ -n "${2:-}" ]] || usage
  case "$1" in
    --init-json)
      init_json="$2"
      [[ -f "$init_json" ]] || { echo "No such file: $init_json" >&2; exit 1; }
      ;;
    --gpu-control-token-file)
      gpu_token_file="$2"
      [[ -f "$gpu_token_file" ]] || { echo "No such file: $gpu_token_file" >&2; exit 1; }
      ;;
    --account | --remove-account)
      [[ "$2" =~ ^(plan|api):[a-z0-9_]{1,40}$ ]] || { echo "Bad account name: $2 (use plan:name or api:name; lowercase letters, digits, _)" >&2; exit 1; }
      if [[ "$1" == "--account" ]]; then accounts+=("$2"); else removed+=("$2"); fi
      ;;
    *) usage ;;
  esac
  shift 2
done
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
  unset VAULT_TOKEN SECRET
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

# 계정마다 값을 묻는다. 값은 화면이나 명령줄에 내지 않고 임시 파일로만 옮긴다.
: >"$tmp/changes"
for account in "${accounts[@]}"; do
  if [[ "$account" == plan:* ]]; then label="token from 'claude setup-token'"; else label="API key"; fi
  read -r -s -p "$account: $label (hidden): " SECRET
  echo
  printf '%s\t%s\n' "$account" "$SECRET" >>"$tmp/changes"
  unset SECRET
done
for account in "${removed[@]}"; do printf '%s\t\n' "$account" >>"$tmp/removed"; done

if [[ ${#accounts[@]} -gt 0 || ${#removed[@]} -gt 0 || -n "$gpu_token_file" ]]; then
  touch "$tmp/removed"
  python3 - "$tmp/changes" "$tmp/removed" "$tmp/payload.json" "$gpu_token_file" <<'PY'
import json, sys
def key(account): return "CLAUDE_" + account.replace(":", "_").upper()
# API 키는 만든 곳에 따라 sk-ant-api, sk-ant-usr처럼 앞부분이 다르다. 구독 토큰과 관리 키를 잘못 넣은 것만 거른다.
def problem(kind, secret):
    if len(secret) < 40 or any(ch.isspace() for ch in secret): return "the value is too short or has spaces"
    if kind == "plan" and not secret.startswith("sk-ant-oat"): return "expected a token from 'claude setup-token' (sk-ant-oat...)"
    if kind == "api" and not secret.startswith("sk-ant-"): return "expected an API key (sk-ant-...)"
    if kind == "api" and secret.startswith("sk-ant-oat"): return "this is a subscription token; use plan:NAME instead"
    if kind == "api" and secret.startswith("sk-ant-admin"): return "this is an admin key, which cannot call models"
    return None
out = {}
for line in open(sys.argv[2]): out[key(line.split("\t")[0])] = None
for line in open(sys.argv[1]):
    account, secret = line.rstrip("\n").split("\t", 1)
    secret = secret.strip()
    kind = account.split(":")[0]
    wrong = problem(kind, secret)
    if wrong: raise SystemExit(f"{account}: {wrong}; nothing was stored.")
    out[key(account)] = secret
if sys.argv[4]:
    token = open(sys.argv[4], encoding="utf-8-sig").read().strip()
    if len(token) < 16 or any(ch.isspace() for ch in token):
        raise SystemExit("GPU Control token file: expected one token; nothing was stored.")
    out["GPU_CONTROL_TOKEN"] = token
with open(sys.argv[3], "w") as f: json.dump(out, f)
PY
  chmod 0600 "$tmp/payload.json"
  k3s kubectl cp "$tmp/payload.json" "vault/vault-0:$pod_payload" >/dev/null
  # patch는 같은 자리의 다른 키(LITELLM_API_KEY, 다른 계정)를 지키고, null을 준 키는 지운다. put은 자리 전체를 갈아 끼운다.
  if vault_cmd kv metadata get -mount=kv ai/snowball-runner >/dev/null 2>&1; then
    vault_cmd kv patch -mount=kv ai/snowball-runner "@$pod_payload" >/dev/null
  elif [[ ${#removed[@]} -eq 0 ]]; then
    vault_cmd kv put -mount=kv ai/snowball-runner "@$pod_payload" >/dev/null
  else
    echo "kv/ai/snowball-runner does not exist, so there is nothing to remove." >&2
    exit 1
  fi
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

[[ ${#accounts[@]} -eq 0 ]] || echo "Stored in kv/ai/snowball-runner: ${accounts[*]}. The values were not printed."
[[ ${#removed[@]} -eq 0 ]] || echo "Removed from kv/ai/snowball-runner: ${removed[*]}."
[[ -z "$gpu_token_file" ]] || echo "Stored GPU_CONTROL_TOKEN in kv/ai/snowball-runner. The value was not printed."
echo "Updated the snowball-vso policy (kv/ai/snowball-runner, kv/mcp/watch-skill)."
echo "Check the runner with: sudo k3s kubectl -n snowball logs deployment/snowball-runner --tail=5"

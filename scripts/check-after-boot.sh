#!/usr/bin/env bash
# Read-only health report after a Windows or WSL restart. Changes nothing.
set -uo pipefail

[[ $EUID -eq 0 ]] || { echo "Run with sudo." >&2; exit 2; }
fail=0
ok() { printf 'OK    %s\n' "$1"; }
warn() { printf 'WARN  %s\n      -> %s\n' "$1" "$2"; }
bad() { printf 'FAIL  %s\n      -> %s\n' "$1" "$2"; fail=1; }
k() { k3s kubectl "$@"; }

systemctl is-active --quiet k3s && ok "k3s is running" || bad "k3s is not running" "systemctl status k3s"
for unit in home-server-wsl-gpu-metrics.timer; do
  systemctl is-active --quiet "$unit" && ok "$unit" || warn "$unit is not active" "systemctl status $unit"
done

if ! systemctl is-active --quiet zot; then bad "zot registry is not running" "systemctl status zot"
elif curl -fsS -o /dev/null http://127.0.0.1:5000/v2/; then ok "zot registry answers"
else bad "zot registry does not answer on 127.0.0.1:5000" "journalctl -u zot -n 50"; fi

nodes="$(k get nodes --no-headers 2>/dev/null)"
[[ -n "$nodes" ]] || { bad "Kubernetes API does not answer" "journalctl -u k3s -n 50"; exit 1; }
grep -qv ' Ready' <<<"$nodes" && bad "node is not Ready" "k3s kubectl describe node" || ok "node is Ready"

sealed="$(k exec -n vault vault-0 -- vault status -format=json 2>/dev/null | python3 -c 'import json,sys; print(json.load(sys.stdin)["sealed"])' 2>/dev/null)"
case "$sealed" in
  False) ok "Vault is unsealed" ;;
  True) bad "Vault is sealed" "k3s kubectl exec -it -n vault vault-0 -- vault operator unseal (3 times)" ;;
  *) bad "Vault status unavailable" "k3s kubectl get pods -n vault" ;;
esac

apps="$(k get applications -n argocd --no-headers -o custom-columns=N:.metadata.name,S:.status.sync.status,H:.status.health.status 2>/dev/null)"
unhealthy="$(awk '$2 != "Synced" || $3 != "Healthy"' <<<"$apps")"
if [[ -z "$apps" ]]; then bad "no Argo CD applications found" "k3s kubectl get applications -n argocd"
elif [[ -n "$unhealthy" ]]; then warn "applications not Synced/Healthy:"$'\n'"$unhealthy" "https://argocd.tail5389e9.ts.net"
else ok "all Argo CD applications are Synced and Healthy"; fi

pods="$(k get pods -A --no-headers --field-selector=status.phase!=Running,status.phase!=Succeeded 2>/dev/null)"
[[ -z "$pods" ]] && ok "no pending or failed pods" || warn "pods not running:"$'\n'"$pods" "k3s kubectl describe pod -n <namespace> <name>"

df --output=pcent /var/lib/home-server-desktop 2>/dev/null | tail -1 | tr -dc '0-9' |
  { read -r used; [[ -n "$used" && "$used" -lt 85 ]] && ok "storage ${used}% used" || warn "storage ${used:-?}% used" "df -h /var/lib/home-server-desktop"; }
exit "$fail"

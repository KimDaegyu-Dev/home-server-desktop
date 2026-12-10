# Vault on K3s

Argo CD installs HashiCorp's Vault Helm chart into the `vault` namespace. The chart runs one Vault server with integrated Raft storage and a `local-path` persistent volume. This is a single-node deployment: the volume survives Pod replacement, but it does not provide node or disk redundancy. Back up snapshots outside the cluster.

Vault listens on HTTP inside the cluster. VSO connects to `http://vault.vault.svc:8200`; the Tailscale Operator exposes the Vault UI/API as the private HTTPS MagicDNS Ingress `vault`. No host IP, host TLS CA, CoreDNS alias, or CA Secret is needed for in-cluster traffic.

## Recovery material

The one-time migration of the previous host Vault into this Helm release is complete. Do not restore over the running cluster.

- Pre-migration Raft snapshot: `/home/eorbr/vault-raft-pre-migration-20261109.snap` (mode `0600`).
- Original init file with the Shamir shares: `/home/eorbr/vault-init.json` (mode `0600`).

Keep both outside Git and copy them to another disk. The snapshot predates later secret changes, so take current snapshots too (see [`backup-restore.md`](backup-restore.md)).

To rebuild an empty, uninitialized Vault from a snapshot, run `sudo bash scripts/restore-vault-raft.sh <snapshot>`. The script refuses an initialized destination. Wait for the restore to finish in `kubectl logs -n vault vault-0`, then unseal with three of the key shares that belong to the snapshot. A restored snapshot also restores its Kubernetes auth configuration; `scripts/bootstrap-vault-tailscale.sh --auth-only` repoints TokenReview at the in-cluster API. Finally remove `/tmp/vault-destination-init.json` and `/tmp/vault-raft-source.snap` from the Vault Pod.

Auto Unseal is intentionally not configured. Vault uses Shamir 3-of-5 and must be manually unsealed after a Vault pod or WSL restart.

## Kubernetes authentication and VSO

The Vault Helm chart grants its ServiceAccount Kubernetes TokenReview permission. Configure the Kubernetes auth method to call `https://kubernetes.default.svc` and use the Vault Pod's projected ServiceAccount token and mounted cluster CA. VSO presents a short-lived ServiceAccount JWT whose audiences include both `vault` and the Kubernetes API. Keep the Tailscale Vault role restricted to the `tailscale/tailscale-vault-auth` ServiceAccount and its read-only KV policy.

Run `scripts/bootstrap-vault-tailscale.sh` from Ubuntu after Vault is restored and unsealed, VSO is installed, and the Argo CD credentials Application has created its ServiceAccount. The script talks to Vault through `kubectl exec` and stores the OAuth values in Vault KV; it does not place credentials in Git.

## Fresh setup

1. Run `prepare-host.yml`, `install-k3s.yml`, and `bootstrap-argocd.yml` from `ansible/inventory/wsl.yml`.
2. Configure Tailscale policy/credentials and initialize Vault once after Argo CD installs the chart.
3. Save the init output and unseal shares in a protected file outside the repository. Unseal with the configured threshold after each host reboot.
4. Configure Kubernetes auth and write required application secrets into Vault. Argo CD and VSO then reconcile the app manifests and Kubernetes Secrets.

The Helm chart version, Vault image, PVC size/storage class, and cluster Applications are versioned in Git. The Vault data and initialization material are not.

## References

- [HashiCorp Vault Helm deployment](https://developer.hashicorp.com/vault/docs/deploy/kubernetes/helm/run)
- [Vault Kubernetes auth](https://developer.hashicorp.com/vault/docs/auth/kubernetes)
- [Vault Raft snapshots](https://developer.hashicorp.com/vault/docs/sysadmin/snapshots)
- [Vault Raft snapshot restore](https://developer.hashicorp.com/vault/docs/sysadmin/snapshots/restore)

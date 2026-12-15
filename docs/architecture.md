# Architecture

```text
GitHub home-server-desktop
  ├─ Ansible: WSL2 Ubuntu host preparation, K3s install, Argo CD bootstrap
  └─ Argo CD root Application
       ├─ Vault Helm chart + Raft PVC
       ├─ Vault Secrets Operator
       └─ ApplicationSet ── clusters/wsl/apps/catalog/*.yaml ──> one Application each

Vault Pod ── Kubernetes Service / HTTP ──> VSO ──> app Kubernetes Secrets
Tailnet device ── HTTPS MagicDNS ──> Tailscale proxy ──> Kubernetes Service
```

Git contains the repeatable configuration. Vault data, init keys, root tokens, kubeconfigs, and app secret values stay outside Git. Vault uses single-node integrated Raft storage backed by a local-path PVC; its snapshots must be stored outside the cluster.

Ansible does not install the Vault server. Argo CD installs the HashiCorp Vault chart and manages its configuration. Vault remains manually initialized and Shamir-unsealed; Kubernetes auth is configured after initialization so Vault can use its in-cluster ServiceAccount and Kubernetes API Service. VSO then syncs narrowly scoped KV values into Kubernetes Secrets.

The Tailscale Operator terminates HTTPS for the Argo CD and Vault Ingresses. Argo CD's backend therefore runs in insecure HTTP mode inside the cluster; the public-facing connection remains HTTPS over the tailnet. The `bootstrap-argocd.yml` playbook applies this server setting and restarts the server when it changes.

K3s uses its bundled containerd runtime. Docker Desktop image cache and named volumes are not shared with K3s. The images under `images/` (LiteLLM with Headroom, MCPProxy, Agent Browser, Graphiti embedder) are built on the host with Buildah by `bootstrap-argocd.yml` and pushed to the zot registry on the host (`127.0.0.1:5000`), which runs outside the cluster under systemd. K3s asks zot first for every image; Hauler fills it with the upstream images and charts listed in `hauler/manifest.yaml`. See [`registry.md`](registry.md). Persistent data is not in Git; see [`backup-restore.md`](backup-restore.md).

## Argo CD application layout

The root Application applies Vault, Vault Secrets Operator, and the ApplicationSet. The ApplicationSet generates every other Application from the catalog files in `clusters/wsl/apps/catalog/`; Argo CD does not apply those files directly. Each generated Application reconciles independently with automated sync, self-heal, pruning, and retry. RollingSync is not used because it disables automated sync for generated Applications.

Deletion behaviour:

- The ApplicationSet sets `preserveResourcesOnDeletion: true`. Deleting a catalog file removes the generated Application but leaves its resources in the cluster, orphaned. Remove them by hand if they are no longer wanted.
- Pruning still applies inside a living Application: a resource removed from its manifests or chart output is deleted.
- PVCs written as manifests under `apps/` carry `Prune=false,Delete=false`. PVCs created by Helm charts do not get this annotation from this repository.

## Components

| Area | Applications | Source |
| --- | --- | --- |
| Secrets, ingress, identity | `vault`, `vault-secrets-operator`, `platform-credentials`, `platform-ingress`, `tailscale-operator`, `authentik`, `authentik-postgresql` | charts, `infra/` |
| Monitoring | `monitoring-stack`, `monitoring-alloy`, `gpu-observability`, `grafana-mcp` | charts, `infra/`, `apps/` |
| LLM | `litellm`, `langfuse`, `clickhouse-operator`, `cert-manager`, `ai-credentials`, `ai-observability` | charts, `infra/` |
| Agent tools | `mcp-stack` (MCPProxy, SearXNG), `ai-memory`, `graphiti`, `graphify`, `watch-skill`, `agent-browser`, `skillshare` | `apps/` |
| Kanzo | `kanzo`, `kanzo-sandbox`, `kanzo-agent-worker` | [kanzo-platform](https://github.com/KimDaegyu-Dev/kanzo-platform); only the catalog files are here |
| Snowball | `snowball` (app server, runner, MongoDB) | `apps/`; both images are built from the Snowball repository with `deploy/build-image.sh`. The runner's Claude token lives in Vault at `kv/ai/snowball-runner` (`scripts/bootstrap-snowball-vault.sh`) |

Authentik provides OIDC for Argo CD, Vault, Grafana, Langfuse, LiteLLM, and MCPProxy. OAuth client secrets and the Grafana MCP credentials live in Vault and are delivered with Vault Secrets Operator or the one-time service bootstrap scripts. Grafana MCP is a ClusterIP-only Streamable HTTP service, reached through MCPProxy and guarded by a bearer token.

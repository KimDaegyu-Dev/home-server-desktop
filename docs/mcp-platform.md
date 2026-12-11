# Unified MCP platform

## Request path

```text
Agent client
  -> https://mcp.tail5389e9.ts.net/mcp (Tailnet HTTPS, scoped agent token)
  -> smart-mcp-proxy/mcpproxy-go Server Edition (single replica, persistent config, OTel spans)
       -> SearXNG MCP adapter -> private SearXNG JSON API -> public search engines
       -> Context7 documentation lookup
       -> UI Skills registry (public remote; list_skills, get_skill)
       -> ai-memory read-only MCP tools
       -> Graphiti project and event memory (query tools only; candidate facts)
       -> Graphify code graph for the pinned home-server-desktop revision
       -> Kanzo task board (from kanzo-platform)
       -> Watch Skill video knowledge (read-only MCP tools behind bearer auth)
       -> Agent Browser (limited browse/read tools; no arbitrary eval)
       -> Grafana MCP (approved dashboard and Prometheus tools)
       -> Skillshare MCP server (in-cluster)
  -> Alloy -> Prometheus metrics (traces are not forwarded)
```

Agent clients are meant to use only the MCP gateway. The backends stay on ClusterIP Services; SearXNG's web UI additionally has its own tailnet Ingress. Some backends limit their own tools (for example Grafana MCP's `--enabled-tools` in `apps/grafana-mcp/deployment.yaml`); the remaining restrictions noted above rely on MCPProxy quarantine and agent-token settings stored on its PVC, not in Git. MCPProxy is deliberately one replica with a `Recreate` strategy: Server Edition keeps OAuth state in-process and its Bolt database uses an exclusive lock. Its config, user records, agent tokens and tool index live on a PVC with `/data/mcp_config.json`; a one-time init container seeds the initial file so the Web UI can save later changes. Authentik signs in the administrator at `/ui/`; MCP clients use separately issued, scoped agent tokens in `Authorization` or `X-API-Key` headers. The browser session is not an MCP credential.

## Gateway and upstreams

`apps/mcp-stack` contains SearXNG, the read-only `searxng_search` HTTP adapter, MCPProxy, and two Tailnet Ingresses (`mcp`, `searxng`). The upstream list is in `apps/mcp-stack/mcpproxy-config.yaml`: Context7, UI Skills, Grafana, ai-memory, Graphify, Kanzo, Watch Skill, Graphiti, Agent Browser, SearXNG, and Skillshare. That file only seeds a new PVC, so later changes made in the UI take precedence over Git. New upstream tools are reviewed in MCPProxy's quarantine before use; issue an agent token with only the servers and permission tiers needed by that client. The search adapter returns source URLs and snippets and marks results as untrusted input. JSON search output is enabled because SearXNG returns 403 when a client asks for a format absent from `search.formats`.

MCPProxy reaches Grafana MCP over its ClusterIP DNS name. Grafana MCP's DNS-rebinding protection allowlists that exact service host and port. Keep the allowlist aligned with the backend URL; a custom `Host` entry in backend headers may not override the HTTP transport's host derived from the URL.

MCPProxy connects to Kanzo at `http://kanzo-web.kanzo.svc.cluster.local:8080/mcp`. Kanzo's manifests, access rules, and operations are documented in [kanzo-platform](https://github.com/KimDaegyu-Dev/kanzo-platform).

MCPProxy Server Edition aggregates upstream MCP tools and scopes them to server access and agent-token permissions. The former `allowed_tools` YAML policy belonged to a different product and is not used by this deployment. Review the discovered tool names in the new UI and keep unsafe or out-of-scope tools quarantined.

SearXNG has a tailnet Ingress (`https://searxng.tail5389e9.ts.net`, no Authentik login) and no PVC. Its cache and `/tmp` are ephemeral; queries go to external search engines and may be sensitive. Context7 is used through its public remote MCP endpoint without an API key, so it has provider rate limits and receives library lookup queries. Grafana MCP has no Ingress, so agents have one MCP endpoint. MCPProxy receives the Grafana MCP server token from Vault through a role that can read only `kv/monitoring/grafana-mcp`. SearXNG's session-encryption secret is in `kv/mcp/searxng`. MCPProxy's Authentik client secret, API key, and credential-encryption key are in `kv/mcp/mcpproxy`; the API scrape key is separately scoped at `kv/monitoring/mcpproxy`. A legacy OAuth signing key is retained only for rollback and is not used by the new product.

The new server stores user sessions and agent-token metadata in its PVC-backed database. The PVC is single-node local-path storage, and no scheduled job backs it up (see [`backup-restore.md`](backup-restore.md)). SearXNG stores no user corpus. Do not enable any request-payload logging without deciding redaction, retention, access, and backup first.

The MCP ingress is Tailnet-only through Tailscale Operator and uses `mcp.tail5389e9.ts.net`. The new UI is at `https://mcp.tail5389e9.ts.net/ui/`; its Authentik callback is `https://mcp.tail5389e9.ts.net/api/v1/auth/callback`. After SSO, create a scoped agent token in the UI and configure the MCP client to send it as `X-API-Key` or `Authorization: Bearer`. `scripts/bootstrap-mcp-vault.sh` prepares the stable credentials and narrow Vault roles before GitOps sync. The SearXNG adapter is a separate HTTP service because the distroless Server Edition image cannot host the prior stdio helper.

## Data and persistence

| Service | Source of truth | Data written | Persistence / backup decision | Exposure |
| --- | --- | --- | --- | --- |
| ai-memory | Its PVC (imported once from the earlier WSL data) | SQLite, wiki, model files, bearer-protected MCP | 2Gi PVC; no scheduled backup. | MCPProxy only; keep to read tools until a reviewed-write flow exists. |
| Graphiti | Approved project and interaction events | Temporal entity and relationship graph; inferred facts must be candidates until reviewed | FalkorDB and multilingual FastEmbed model cache use PVCs; daily RDB snapshots remain on a separate PVC for 14 days. This is same-node protection, not off-node backup; export encrypted copies off-node before storing valuable user history. | ClusterIP only. The reference MCP server has no native auth, so never expose it directly. |
| Graphify | Public `home-server-desktop` repository at the revision pinned in `apps/graphify/graphify.yaml` and `versions.yml` | Rebuildable AST code graph; docs and non-code files are excluded so no semantic model upload occurs | Rebuilt in an init container from the exact commit; graph stored on a 1Gi PVC and source revision recorded alongside it. Inferred edges remain labeled as inferred and are not promoted to confirmed memory. | ClusterIP plus NetworkPolicy from `mcp`; query tools only through MCPProxy. |
| Context7 | Upstream Context7 documentation service | Search query and library/version selection go to the external provider; no local corpus | No local persistence. Add an API key from Vault if rate limits require it; do not commit a provider token. | Outbound MCP backend only. |
| UI Skills | Upstream `https://www.ui-skills.com/mcp` skill registry | Skill names and lookup queries go to the external provider; no local corpus | No local persistence and no API key. Returned skill markdown is untrusted third-party instructions; review it before adding anything under `.skillshare/skills/`. | Outbound MCP backend only; `list_skills` and `get_skill`. |
| agent-browser | Target websites and transient browser session | Page content and screenshots may contain personal data | Ephemeral browser profile, 1Gi temporary storage, 256Mi shared memory, and 2Gi memory limit; no host browser profile, Docker socket, or persistent downloads. NetworkPolicy permits public HTTP(S) only and excludes common private/reserved ranges. | MCPProxy only; no browser UI ingress. The backend also requires a bearer token and the gateway exposes only the reviewed browse/read subset. |
| watch-skill | Index and lesson databases on its PVC | `watch_video` ingests a video and writes its index, frames and cache; `ask_video` and `get_moment` query indexed content | 5Gi data PVC with cache capped at 2Gi; nightly CronJob to a separate 5Gi PVC, at most two archives and none older than 14 days. Same node, so not an off-node backup. | MCPProxy only through a constant-time bearer-auth sidecar; approve only `watch_video`, `ask_video`, `get_moment`, not `capture`, `forget`, or workspace-control tools. `watch_video` can fetch public URLs and write durable data. |
| Kanzo | See [kanzo-platform](https://github.com/KimDaegyu-Dev/kanzo-platform) | Tasks and project notes | See kanzo-platform. | MCPProxy upstream. |
| LiteLLM | Existing LiteLLM deployment and PostgreSQL | Requests, usage, cost, virtual keys | Reuse the existing endpoint and database; do not deploy a second proxy or database. API keys remain in Vault. | Existing Tailnet HTTPS endpoint; MCPProxy only receives a deliberately scoped credential if a backend requires it. |
| Langfuse | Existing Langfuse deployment and ClickHouse/PostgreSQL | Prompt/response traces and evaluations | Covered only by the cold PVC archive; trace retention must be bounded before adding more spans. Avoid duplicating prompt bodies in MCPProxy WAL. | Existing Tailnet HTTPS endpoint. |

The Snowball knowledge service (Fuseki, Neo4j, Qdrant) is not deployed and its original Compose data has not been migrated; do not prune those Docker volumes before the data is located and verified.

## Observability and evaluation

MCPProxy is configured to export OTLP spans to Alloy and exposes Prometheus metrics. LiteLLM reports model latency and token usage as metrics through Alloy to Prometheus. Alloy has no trace pipeline, so neither tool spans nor model spans reach Langfuse. Restoring that export is a prerequisite for linked traces or evaluation scores.

Each tool addition must pass the following before it is approved out of MCPProxy quarantine:

1. Check backend health and the exact `tools/list` names.
2. Check a fresh client connection with a scoped agent token and confirm the MCP endpoint is the only configured server.
3. Make one representative request and confirm only intended tools were called.
4. Check latency and errors in Prometheus/Grafana and LiteLLM spend. Trace inspection in Langfuse is unavailable until trace export is restored.
5. Confirm inferred content remains a candidate until a user reviews it, and that no search result or tool response is promoted to confirmed memory by default.

## Credentials

Before the first sync on a new cluster, run `scripts/bootstrap-mcp-vault.sh`, then `scripts/bootstrap-watch-skill-vault.sh` and `scripts/bootstrap-graphiti-vault.sh` once LiteLLM is healthy. They reuse existing values and never print secrets. Wait for the VaultStaticSecrets to become Ready.

The Watch Skill package can download or update ffmpeg, yt-dlp, and deno at runtime. Do not expose its doctor or capture tools; binary reproducibility is a remaining constraint until those assets are built into an image.

## Skillshare client configuration

The Skillshare CLI writes native MCP client config; it is not the MCP gateway. A separate `apps/skillshare` deployment serves Skillshare's MCP tools to the gateway. Its pinned release and verified installers are in `versions.yml` and `scripts/install-skillshare.*`. The tracked project config is `.skillshare/config.yaml`, and approved skills live under `.skillshare/skills/`. The initial `home-server` entry targets Codex and contains only the Tailnet MCP URL; No credential is stored in Git; supply the agent token on the client side.

Install on Windows with `.\scripts\install-skillshare.ps1`, or in WSL/Linux with `bash scripts/install-skillshare.sh`. Preview changes with `skillshare sync mcp --project --dry-run --json`; apply with `skillshare sync mcp --project`. Skillshare writes the project-scoped `.codex/config.toml`; Codex must trust the repository before project MCP servers load. Remove older direct server entries from client configs so clients list only `home-server`.

Only reviewed skills belong under `.skillshare/skills/`. Use the included `home-server-mcp` skill for source citations and the rule that inferred facts remain review candidates until the user confirms them. Discover external skills with a `find-skills` workflow, inspect their source and permissions, and add them only after human approval. Skillshare MCP checks can confirm URL reachability, but tool calls need a client holding a valid agent token. The project config is tracked in `.skillshare/config.yaml`; `.codex/` is generated client output and is ignored.

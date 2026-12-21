# Tailscale Kubernetes Ingress

The Tailscale Kubernetes Operator is managed by Argo CD. It exposes selected Kubernetes Services as HTTPS MagicDNS names reachable only from devices in the tailnet. It does not use Windows port forwarding, `kubectl port-forward`, Tailscale Serve, or Funnel.

## Operator and secret flow

- Argo CD installs the pinned stable Helm chart `tailscale-operator` version `1.104.4` into `tailscale`.
- The chart uses the `operator-oauth` Secret. Vault Secrets Operator syncs its `client_id` and `client_secret` fields from Vault KV v2 path `kv/tailscale/operator`.
- The Vault policy and Kubernetes auth role restrict access to the `tailscale/tailscale-vault-auth` ServiceAccount and only that KV path.
- The OAuth client needs Write scopes for `General/Services`, `Devices/Core`, and `Keys/Auth Keys`, with `tag:k8s-operator` allowed. Do not put its values in Git.

## Tailnet setup

In the Tailscale admin console:

1. Enable MagicDNS and HTTPS certificates.
2. Merge these owners into the existing tailnet policy; retain any existing policy entries. The empty owner list on `tag:k8s-operator` means tailnet admins own that tag. The second line delegates `tag:k8s` ownership to the operator so it can create tagged proxy devices:

   ```json
   "tagOwners": {
     "tag:k8s-operator": [],
     "tag:k8s": ["tag:k8s-operator"]
   }
   ```

3. The existing OAuth client should have the three Write scopes above and be permitted to use `tag:k8s-operator`. Keep using the same credential so the current Vault value remains valid.
4. Allow intended users or groups to reach tagged ingress proxies on TCP 443 in the tailnet policy. Do not enable Funnel unless public Internet access is deliberately required.

The Tailscale Operator applies `tag:k8s-operator` to its own node and `tag:k8s` to ingress proxy devices. The `tagOwners` relationship authorizes the operator tag to create proxy nodes under `tag:k8s`; it does not grant user access to those proxies. User traffic access is separately controlled by the tailnet grants/ACL rules.

## Ingress pattern

An app keeps a `ClusterIP` Service and adds an Ingress only when tailnet access is needed:

```yaml
apiVersion: networking.k8s.io/v1
kind: Ingress
metadata:
  name: app
  namespace: app
spec:
  ingressClassName: tailscale
  tls:
    - hosts:
        - app
  rules:
    - http:
        paths:
          - path: /
            pathType: Prefix
            backend:
              service:
                name: app
                port:
                  number: 8080
```

Vault runs inside K3s in namespace `vault`; its Ingress points directly to the Vault Service. Vault uses HTTP within the cluster, while Tailscale terminates external HTTPS using its MagicDNS certificate. VSO connects to `http://vault.vault.svc:8200`.

The Ingresses defined in this repository use these tailnet hostnames:

| Hostname | Namespace | Defined in |
| --- | --- | --- |
| `argocd`, `vault`, `authentik`, `grafana`, `prometheus` | `argocd`, `vault`, `authentik`, `monitoring` | `infra/cluster-ingress/` |
| `litellm`, `langfuse` | `litellm`, `langfuse` | `infra/ai-observability/` |
| `mcp`, `searxng` | `mcp`, `search` | `apps/mcp-stack/` |
| `snowball` | `snowball` | `apps/snowball/` |
| `tailnet-proxy` | `tailnet-proxy` | `apps/tailnet-proxy/pac/` (serves `/proxy.pac`) |

`tailnet-armydev` is not an Ingress: it is a TCP proxy into another tailnet, tagged `tag:tailnet-proxy` and opened to named devices only. Its tag owner and grant are in [`tailnet-proxy.md`](tailnet-proxy.md).

Kanzo's Ingress is defined in [kanzo-platform](https://github.com/KimDaegyu-Dev/kanzo-platform). Read the full `https://<tailnet>.ts.net` addresses from `kubectl get ingress -A` after the Operator authenticates and issues certificates. The addresses only work from devices connected to the tailnet.

### Shared ingress proxy (ProxyGroup)

The Ingresses in the first four rows of the table carry `tailscale.com/proxy-group: ts-ingress`. One pod, `ts-ingress-0` (the `ProxyGroup` in `infra/cluster-ingress/proxygroup.yaml`, one replica because the cluster has one node), serves all of them. For each such Ingress the operator creates a Tailscale Service `svc:<hostname>` with its own address and certificate, so the hostnames appear under Services in the admin console, not under Machines. Without the annotation the operator starts one proxy pod per Ingress.

- **Adding an Ingress**: add the annotation to the example above. The hostname still comes from `tls.hosts`.
- **Tailnet policy**: the pod may only host these Services if the policy auto-approves it. Without this block the Ingress stays without an address and no certificate is issued:

  ```json
  "autoApprovers": {
      "services": {
          "tag:k8s": ["tag:k8s"],
      },
  },
  ```

  The Services are tagged `tag:k8s`, so a grant whose `dst` includes `tag:k8s` covers them. If the block is added while the pod is already running, restart the pod (`kubectl -n tailscale delete pod ts-ingress-0`); it did not pick up the new certificate domain by itself.
- **Moving an existing Ingress**: adding the annotation switches it in place. The operator removes the standalone proxy and reuses the hostname; the name was unreachable for two to three minutes each time.
- **Shared fate**: all of these hostnames go down together if `ts-ingress-0` does.

The Ingresses defined in other repositories (kanzo-platform, comfyui-studio) use the same annotation and the same pod. Still on their own proxies: `tailnet-proxy` and `tailnet-armydev`, whose NetworkPolicies and `tag:tailnet-proxy` grant depend on a dedicated proxy pod.

### Shared egress proxy (ProxyGroup)

Egress Services can share one proxy pod the same way. The `ProxyGroup` `ts-egress` (second document in `infra/cluster-ingress/proxygroup.yaml`, one replica) serves every egress Service that carries `tailscale.com/proxy-group: ts-egress`. Without the annotation the operator starts one proxy pod per Service.

- **Using it**: create an `ExternalName` Service with `tailscale.com/tailnet-fqdn: <machine>.<tailnet>.ts.net` and `tailscale.com/proxy-group: ts-egress`. `externalName` is a placeholder that the operator rewrites; keep Argo CD from reverting it as the existing egress Services do.
- **Split by trust level, not by app**: put workloads that trust each other on one group, and give a less trusted workload its own proxy.
- **NetworkPolicy caveat**: the operator assigns the pod port for each target on the group, so you cannot pick it. A consumer that is allowed to reach a group pod can reach every target on that pod.
- **`snowball/gpu-control` stays standalone**: the Snowball runner executes agent code, and its NetworkPolicy allows only its dedicated proxy pod on port 8790. A shared group cannot be narrowed that way.
- Egress Services in other repositories (comfyui-studio) use the same annotation and the same pod.
- **Moving an existing standalone egress Service**: the traffic switches to the group with no downtime, but the old proxy is not removed. The operator's standalone reconciler skips Services that carry the `proxy-group` annotation, so the old `ts-<name>-*` StatefulSet, headless Service and Secret in namespace `tailscale`, and its device on the tailnet, stay until you delete them by hand. (Moving between ProxyGroups does clean up the previous group's resources.)

## References

- [Install the Tailscale Kubernetes Operator](https://tailscale.com/docs/kubernetes-operator/install-operator)
- [Tag customization and ownership](https://tailscale.com/docs/kubernetes-operator/reference/tags)
- [Expose a cluster workload to your tailnet](https://tailscale.com/docs/kubernetes-operator/ingress/expose-workload-to-tailnet-l7)
- [Vault authentication for VSO](https://developer.hashicorp.com/vault/docs/deploy/kubernetes/vso/sources/vault/auth)

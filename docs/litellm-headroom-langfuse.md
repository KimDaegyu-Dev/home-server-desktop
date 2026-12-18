# LiteLLM, Headroom, Langfuse

## 구성

```text
Tailnet client → Tailscale HTTPS → LiteLLM (virtual-key API / Authentik UI)
                                  → Headroom callback → Tailscale egress
                                                       → Windows llama-swap 127.0.0.1:8081
LiteLLM OTLP → Alloy → Prometheus → Grafana 대시보드 (메트릭만)
LiteLLM langfuse callback → Langfuse (메타데이터만: 모델, 토큰, 지연시간, 서비스)
```

LiteLLM, Headroom, Langfuse, VaultStaticSecret, Alloy, Langfuse 저장소 경보는 `clusters/wsl/apps/catalog/`에서 배포합니다.

Tailscale Ingress로 `litellm.tail5389e9.ts.net`과 `langfuse.tail5389e9.ts.net`을 제공합니다. 두 UI는 Authentik OIDC를 사용하고, LiteLLM API는 별도의 virtual key로 인증합니다. LiteLLM의 Headroom callback은 모델 요청을 기존 Windows llama-swap으로 전달하기 전에 메시지를 압축합니다. LiteLLM은 OTLP telemetry를 Alloy로 보내고, Alloy는 메트릭만 Prometheus에 씁니다.

> **Langfuse에는 메타데이터만 보냅니다.** LiteLLM의 `langfuse` callback이 trace를 직접 보내고, `turn_off_message_logging: true`로 프롬프트와 응답 본문은 어떤 callback에도 기록하지 않습니다. Alloy를 거치는 OTel trace 경로는 계속 꺼져 있습니다(커밋 `2eec578`).

본문을 다시 기록하도록 바꾸면 이미지(base64)를 포함한 프롬프트가 Langfuse에 저장됩니다. Langfuse OSS self-hosted 구성은 기본적으로 trace를 자동 만료하지 않으므로 ClickHouse PVC 사용량을 감시합니다. `LangfusePersistentVolumeNearlyFull` 경보는 Langfuse PVC가 85% 이상 찼을 때 발생합니다.

### 예외: Snowball의 patch-surface

Snowball의 조작형 블록을 "에이전트에게 보내기"로 고치는 작업(`patch-surface`)만은 본문을 남긴다(2026-12-17 사용자 결정). LiteLLM을 거치지 않고 Snowball 실행기와 앱 서버가 Langfuse 수집 API로 직접 보낸다.

- 프로젝트: Langfuse의 `snowball`. 키는 Vault `kv/ai/snowball-runner`의 `LANGFUSE_PUBLIC_KEY`, `LANGFUSE_SECRET_KEY`에 둔다. 키가 없으면 보내지 않고 작업은 그대로 돈다.
- 남기는 것: 그때의 화면 원문(OpenUI Lang)과 데이터 모델, 사용자가 쓴 한 줄, 받은 패치, 모델·깊이·걸린 시간·토큰 사용량. 받아들이면 점수 `accepted` 1, 버리면 0.
- LiteLLM의 `turn_off_message_logging: true`는 그대로다. 다른 작업과 다른 서비스는 계속 메타데이터만 남는다.
- 지표는 Alloy(OTLP 4318)로 보내고 Grafana의 "Snowball surfaces" 대시보드에서 본다. 지표 라벨에는 서피스 id와 자료 id를 넣지 않는다.

## 최초 설치

1. WSL Ubuntu에서 최신 저장소를 받은 뒤 `sudo bash scripts/bootstrap-ai-vault.sh`를 실행합니다. Vault admin token은 숨김 입력합니다. 스크립트는 앱 암호화 키, DB 암호, LiteLLM master key, 브리지 토큰, Authentik OAuth client secrets를 생성해 Vault에 넣습니다. 값은 터미널에 표시하지 않습니다. Langfuse 전용 Authentik secret은 `ai/langfuse-auth`에 별도로 저장하고, Authentik namespace에서만 공유되는 클라이언트 secret 경로를 Langfuse에 복제하지 않습니다. `ai/langfuse` 또는 `ai/litellm` 경로가 이미 있으면 회전을 막기 위해 초기화를 중단합니다.

   처음 bootstrap은 `kv/ai/langfuse-exporter`에 동작하지 않는 자리표시 키를 넣습니다. 4단계에서 실제 프로젝트 키로 바꿔야 LiteLLM이 Langfuse에 trace를 보냅니다.

2. LiteLLM Helm chart와 공식 이미지는 `docker.litellm.ai/berriai` 미러에서 가져옵니다. Headroom callback을 포함한 이미지는 WSL의 Buildah로 빌드한 뒤 K3s containerd에 직접 가져옵니다. Docker Engine과 GHCR은 필요하지 않습니다. 새 호스트는 `bootstrap-argocd.yml`이 Argo CD root Application을 적용하기 전에 이미지를 빌드합니다. 실행 중인 WSL 호스트에서 다시 빌드하려면 다음을 실행합니다.

   ```bash
   sudo bash scripts/build-litellm-headroom.sh
   ```

   강제 재빌드가 필요하면 `--force`를 추가합니다. 버전은 `versions.yml`에 고정합니다.

3. Argo CD는 앱들을 자동 동기화합니다. ClickHouse Operator와 AI Vault/VSO 자격 증명 등 선행 리소스가 먼저 Ready인지 확인하고, VaultStaticSecret이 Ready가 될 때까지 기다립니다. 의존성 리소스가 아직 없으면 sync retry를 확인합니다. LiteLLM DB 스키마 migration은 Argo CD PreSync hook으로 동기화할 때 실행됩니다.

4. Langfuse UI에서 사용자와 프로젝트를 만들고 프로젝트 API key를 발급합니다. 다음 명령은 키를 숨겨 입력받아 Vault에 저장합니다. 저장한 뒤 `sudo bash scripts/litellm-service-keys.sh`를 실행하면 이 키가 `kv/ai/litellm`에 복사되어 LiteLLM의 Langfuse callback이 사용합니다. Alloy는 이 키를 사용하지 않습니다. 키 생성 절차와 서비스 검증은 [`service-checks.md`](service-checks.md)를 참고합니다.

   ```bash
   sudo bash scripts/bootstrap-ai-vault.sh --langfuse-project-keys
   ```

5. Windows GPU 호스트에서 `tailscale serve --tcp=8081 tcp://127.0.0.1:8081`로 llama-swap을 tailnet에 노출합니다(strata-gpu-control의 `Start-GpuControl.ps1`이 설정). LiteLLM은 `infra/ai-observability/llama-swap-egress.yaml`의 Tailscale egress Service `llama-swap.litellm:8081`로 접속하므로 Windows 쪽 브리지, 방화벽 규칙, WSL Endpoint 갱신 timer가 필요 없습니다. 이 포트는 tailnet 안에서 인증 없이 열려 있으므로 Tailscale ACL로 접근 대상을 제한합니다.

6. Authentik에서 callback 주소를 확인합니다.
   - LiteLLM: `https://litellm.tail5389e9.ts.net/sso/callback`
   - Langfuse: `https://langfuse.tail5389e9.ts.net/api/auth/callback/authentik`

## 모델 API와 Headroom

LiteLLM에는 `iq_3s`, `qwen4` 별칭이 설정됩니다. 클라이언트는 이 목록을 `/v1/models`나 `/model_group/info`로 읽습니다. 이미지 입력을 받는 모델에는 `model_info.supports_vision: true`를 붙입니다. ComfyUI Studio는 이 값을 보고 레퍼런스 이미지 프롬프트에 쓸 모델을 고릅니다. 클라이언트는 `https://litellm.tail5389e9.ts.net/v1`에 LiteLLM virtual key를 사용합니다. UI master key는 API 클라이언트에 쓰지 않습니다. 두 모델은 LiteLLM에서 Tailscale egress로 Windows llama-swap에 연결되어 기존 모델 전환 흐름(`gpu-exclusive`)을 따릅니다. `api_key`의 `STRATA_BRIDGE_TOKEN`은 llama-swap이 검사하지 않는 자리표시자입니다.

커스텀 LiteLLM 이미지의 `headroom_proxy_callback.instance`가 `HeadroomCallback` 인스턴스를 제공합니다. callback 오류가 나면 Headroom은 원본 메시지를 전달하는 fail-open 동작을 하므로 운영 로그에서 callback 오류를 살펴봅니다.

## 서비스별 키와 사용량

로컬 LLM을 쓰는 서비스는 각자 LiteLLM virtual key를 하나씩 씁니다. 키 alias는 서비스 이름이고, 모든 모델(`all-proxy-models`)을 쓸 수 있으며, `service:<이름>` 태그가 붙습니다. LiteLLM UI의 Usage 화면에서 키별 토큰 수를 보고, Langfuse에서는 trace의 key alias와 태그로 서비스를 나눕니다. 로컬 모델 단가는 0이라 spend는 0으로 표시됩니다.

| 서비스 | Vault 경로 / 필드 |
|---|---|
| graphiti | `kv/mcp/graphiti` `OPENAI_API_KEY` |
| watch-skill | `kv/ai/watch-skill` `WATCHSKILL_CUSTOM_API_KEY` |
| snowball | `kv/ai/snowball-runner` `LITELLM_API_KEY` |
| graphify | `kv/ai/graphify` `OPENAI_API_KEY` |
| comfyui-studio | `kv/ai/comfyui-studio` `LITELLM_API_KEY` |

키 발급과 갱신은 한 스크립트로 합니다. 이미 Vault에 있는 키는 재사용하고, 다른 필드는 건드리지 않습니다(`kv patch`). 같은 스크립트가 Langfuse 프로젝트 키를 `kv/ai/litellm`에 복사해 LiteLLM callback이 쓰게 합니다.

```bash
sudo bash scripts/litellm-service-keys.sh --token-file /home/eorbr/vault-init.json   # 전체 (토큰을 init 파일에서 읽음)
sudo bash scripts/litellm-service-keys.sh graphify   # 하나만
```

새 서비스는 스크립트의 `SERVICES`에 한 줄을 추가하고, 그 서비스 Pod에 VaultStaticSecret을 연결합니다. 공통 클라이언트 라이브러리는 없습니다. 서비스는 `http://litellm.litellm.svc.cluster.local:4000/v1`(tailnet 밖에서는 `https://litellm.tail5389e9.ts.net/v1`)과 자기 키만 설정합니다.

예전 llama-swap 모델 id(`strata-iq3s`, `strata-qwen4`)는 `router_settings.model_group_alias`로 숨은 별칭을 둡니다.

## 관측과 백업

Grafana의 `LiteLLM gateway` 대시보드는 요청량, 토큰량, GenAI 호출 지연시간을 보여줍니다. 이번 구성에는 Tempo와 Loki가 없습니다.

Prometheus는 30일을 보관합니다. Langfuse OSS trace는 기본적으로 만료되지 않으므로 ClickHouse PVC 사용량을 확인합니다. LiteLLM과 Langfuse의 PVC를 포함한 백업 방법은 [`backup-restore.md`](backup-restore.md)를 봅니다.

## 운영 확인

```bash
sudo k3s kubectl -n argocd get applications ai-credentials langfuse litellm ai-observability
sudo k3s kubectl -n langfuse get vaultstaticsecret
sudo k3s kubectl -n litellm get vaultstaticsecret
sudo k3s kubectl -n monitoring get vaultstaticsecret langfuse-exporter
sudo k3s kubectl -n langfuse get pods,pvc
sudo k3s kubectl -n litellm get pods,pvc,service
sudo k3s kubectl -n monitoring get prometheusrule langfuse-storage
```

Secret 값은 `kubectl get secret -o yaml`이나 Argo CD parameter 화면에 출력하지 마세요.

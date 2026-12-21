# 다른 테일넷으로 나가는 프록시

Windows의 Tailscale 클라이언트는 한 번에 한 테일넷만 씁니다. 개인 테일넷을 켜 둔 채 다른 테일넷(회사 등)의 서비스를 쓰려고, 테일넷마다 파드 하나가 그 테일넷에 기기로 들어가 프록시를 엽니다. 앱은 프록시에 호스트 이름만 넘기고, 이름 해석과 접속은 파드가 그 테일넷 안에서 합니다.

```text
허용된 개인 테일넷 기기
   │ tailnet-<별칭>.<개인 테일넷>.ts.net:1055   (SOCKS5와 HTTP 프록시)
   ▼
Tailscale Operator 프록시 (개인 테일넷, tag:tailnet-proxy)
   ▼
tailnet-proxy-<별칭> 파드 (TUN 모드) ──▶ 대상 테일넷
```

| 별칭 | 접근 방식 | 주소 |
| --- | --- | --- |
| `armydev` | 개인 테일넷 노출 | `tailnet-armydev:1055` |

브라우저와 OS에는 프록시 주소 대신 PAC 파일 하나를 등록합니다. 테일넷별 도메인만 그 테일넷의 프록시로 가고 나머지는 직접 나갑니다.

```text
https://tailnet-proxy.<개인 테일넷>.ts.net/proxy.pac
```

Application은 `tailnet-proxy` 하나이고, 테일넷마다 `apps/tailnet-proxy/tailnets/<별칭>/`이 `apps/tailnet-proxy/base/`를 `tailnet-proxy-<별칭>`이라는 이름으로 한 벌 만듭니다. PVC도 같은 이름입니다.

## 접근 통제

프록시에는 인증이 없습니다. 프록시에 닿는 기기는 곧 대상 테일넷 안에 있는 것과 같고, 대상 테일넷에서는 파드 한 대로만 보입니다. 그래서 누가 닿는지를 두 곳에서 좁힙니다.

- **클러스터 안**: NetworkPolicy가 들어오는 연결을 모두 막습니다. 같은 노드인 WSL 호스트는 닿습니다. 개인 테일넷에 노출한 테일넷은 오퍼레이터 프록시 한 곳만 더 엽니다.
- **개인 테일넷**: 정책의 grant에 적은 기기만 `tag:tailnet-proxy`의 1055에 닿습니다.

대상 테일넷 쪽 규칙이 개인 기기를 거치는 접근을 허용하는지는 그 테일넷 관리자에게 확인합니다.

### 개인 테일넷 정책

Tailscale 관리 콘솔에서 기존 정책에 병합합니다. `tagOwners`는 Application을 배포하기 전에 넣습니다. 없으면 오퍼레이터가 프록시 기기를 등록하지 못합니다.

```json
"hosts": {
    "desktop": "<이 PC의 Tailscale IP>",
    "iphone":  "<iPhone의 Tailscale IP>",
    "linux":   "<프록시를 쓰지 않는 기기의 Tailscale IP>",
},

"tagOwners": {
    "tag:k8s-operator":  ["autogroup:owner", "autogroup:admin"],
    "tag:k8s":           ["tag:k8s-operator"],
    "tag:tailnet-proxy": ["tag:k8s-operator"],
},

"grants": [
    // 전체 허용에서 목적지 tag:tailnet-proxy만 뺀 것
    {
        "src": ["*"],
        "dst": ["autogroup:member", "tag:k8s", "tag:k8s-operator"],
        "ip":  ["*"],
    },
    // 프록시는 지정한 기기만
    {
        "src": ["desktop", "iphone"],
        "dst": ["tag:tailnet-proxy"],
        "ip":  ["tcp:1055"],
    },
],

"tests": [
    { "src": "linux",   "accept": ["tag:k8s:443", "desktop:22"], "deny": ["tag:tailnet-proxy:1055"] },
    { "src": "desktop", "accept": ["tag:k8s:443", "tag:tailnet-proxy:1055"] },
    { "src": "iphone",  "accept": ["tag:tailnet-proxy:1055"] },
],
```

- **grant는 허용만 더합니다.** 기본 정책의 전체 허용(`"dst": ["*"]`)이 남아 있으면 프록시도 모든 기기에 열립니다. "제외" 문법이 없으므로 전체 허용의 목적지를 프록시를 뺀 나머지로 나열합니다.
- **`tests`는 저장할 때 검사됩니다.** 기존 접근이 끊기거나 프록시가 다른 기기에 열리는 정책은 저장이 거부됩니다.
- **정책을 고쳐야 하는 경우**는 둘입니다. 새 기기에 프록시를 허용할 때 `hosts`와 두 번째 grant의 `src`에 추가합니다. 새 태그, 서브넷 라우터를 만들면 첫 grant의 `dst`에 추가하고, exit node를 쓰면 `autogroup:internet`을 넣습니다. 그 밖의 새 기기, 새 Ingress, 새 테일넷 프록시는 그대로 적용됩니다.
- 기기 주소는 `tailscale status`에서 봅니다. WSL은 Windows를 거쳐 나가므로 `desktop`에 포함됩니다.
- 정책을 저장한 뒤 오퍼레이터가 바로 재시도하게 하려면 `sudo k3s kubectl -n tailscale rollout restart deploy/operator`를 실행합니다. 두면 최대 15분쯤 걸립니다.

## 처음 로그인

테일넷마다 한 번입니다. 노드 키는 PVC에 남습니다.

```bash
sudo k3s kubectl -n tailnet-proxy logs deploy/tailnet-proxy-armydev | grep -o 'https://login.tailscale.com/a/[0-9a-zA-Z]*' | tail -1
```

나온 URL을 브라우저에서 열고 대상 테일넷의 계정으로 로그인합니다. 대상 테일넷에는 `TS_HOSTNAME`에 적은 이름(`daegyu-home-pc`)으로 보입니다. 기기 승인이 켜진 테일넷이면 관리자 승인이 필요합니다.

- **계정**: 개인 테일넷과 계정이 달라도 됩니다. 파드는 독립된 기기이고, 어느 테일넷에 들어갈지는 이 URL에서 로그인한 계정이 정합니다. 브라우저가 이미 개인 계정으로 Tailscale에 로그인돼 있으면 그 계정으로 바로 등록되므로 시크릿 창에서 엽니다.
- **시간**: URL은 파드가 시작할 때마다 새로 나오고, 30분(`TS_BOOT_TIMEOUT`) 안에 로그인하지 않으면 컨테이너가 다시 시작합니다. 늦었으면 위 명령으로 새 URL을 다시 뽑습니다.
- **잘못 등록했을 때**: `tailscale status`에 개인 테일넷 기기가 보이면 `tailscale logout`을 실행하고, 개인 테일넷 관리 콘솔에서 기기를 지운 뒤 파드를 재시작합니다.

## 확인

```bash
k() { sudo k3s kubectl -n tailnet-proxy exec deploy/tailnet-proxy-armydev -- "$@"; }
k tailscale status            # 대상 테일넷의 기기가 보여야 합니다
k cat /etc/resolv.conf        # nameserver 100.100.100.100
k tailscale dns status        # 대상 테일넷의 split DNS
k nslookup <대상 호스트>

sudo k3s kubectl -n tailnet-proxy get svc   # EXTERNAL-IP에 tailnet-armydev가 보여야 합니다
curl --proxy socks5h://tailnet-armydev.<개인 테일넷>.ts.net:1055 https://<대상 호스트>
```

이름이 풀리지 않으면 접속보다 DNS부터 봅니다. grant에 없는 기기와 다른 파드에서는 같은 `curl`이 실패해야 합니다.

## 쓰는 법

Windows에서는 짧은 이름 `tailnet-armydev`가 풀립니다. WSL에서는 `tailnet-armydev.<개인 테일넷>.ts.net`처럼 전체 이름을 씁니다.

- **브라우저**: PAC 파일을 한 번 등록하면 평소 쓰는 브라우저에서 대상 테일넷의 주소가 그대로 열립니다.
  - Windows: 설정 → 네트워크 및 인터넷 → 프록시 → "설정 스크립트 사용"에 PAC 주소를 넣습니다. Chrome과 Edge가 이 설정을 따릅니다.
  - macOS: 시스템 설정 → 네트워크 → 세부사항 → 프록시 → "자동 프록시 구성".
  - iPhone: Wi-Fi의 프록시 구성 → "자동"에 PAC 주소를 넣습니다. Wi-Fi에서만 적용됩니다.
  - PAC를 쓰지 않고 창 하나만 프록시로 보내려면 프로필을 따로 둔 Chrome 바로가기를 씁니다. `--user-data-dir`이 없으면 이미 실행 중인 Chrome이 창만 새로 열고 `--proxy-server`는 버립니다.

    ```text
    "C:\Program Files\Google\Chrome\Application\chrome.exe" --user-data-dir="C:\chrome-armydev" --proxy-server="socks5://tailnet-armydev:1055"
    ```

- **Git (HTTPS)**: 대상 호스트에만 프록시를 겁니다.

  ```bash
  git config --global http.https://<대상 Git 호스트>/.proxy socks5h://tailnet-armydev.<개인 테일넷>.ts.net:1055
  ```

- **SSH**: `~/.ssh/config`에 대상 테일넷의 기기를 적으면 `ssh <기기 이름>`으로 붙습니다. `HostName`은 파드가 대상 테일넷의 MagicDNS로 풉니다.

  ```text
  Host <기기 이름>
      HostName <기기 이름>
      User <계정>
      ProxyCommand nc -X 5 -x tailnet-armydev.<개인 테일넷>.ts.net:1055 %h %p
  ```

  Windows의 OpenSSH에는 `nc`가 없으므로 Git for Windows의 `connect.exe`를 씁니다: `ProxyCommand "C:\Program Files\Git\mingw64\bin\connect.exe" -S tailnet-armydev:1055 %h %p`

- **HTTP 프록시만 받는 도구와 iPhone**: 같은 포트가 HTTP 프록시도 받습니다. `HTTPS_PROXY=http://tailnet-armydev.<개인 테일넷>.ts.net:1055`처럼 씁니다.

## PAC 파일

도메인 목록은 Git에 없습니다. 각 테일넷 파드의 `pac-fragment` 컨테이너가 1분마다 `tailscale dns status --json`을 `tailnet-proxy-pac` PVC에 쓰고, `tailnet-proxy-pac` 파드(`apps/tailnet-proxy/pac/pac-server.py`)가 요청을 받을 때 읽어 PAC를 만듭니다.

- **프록시로 가는 도메인**: 그 테일넷의 MagicDNS 접미사와 split DNS 도메인, 그리고 그 하위 이름입니다. 대상 테일넷 관리자가 split DNS를 추가하면 따라옵니다.
- **빠지는 것**: 모든 테일넷에 공통인 `ts.net`, 역방향 영역(`*.arpa`), 프록시 자신의 주소를 포함하는 도메인, `beta` 같은 점 없는 이름. 대상 테일넷의 기기는 `beta.<대상 테일넷>.ts.net`처럼 전체 이름으로 엽니다.
- **같은 도메인을 두 테일넷이 답하면** 더 구체적인 도메인이 먼저이고, 같으면 별칭 순서가 빠른 쪽입니다.
- **프록시 주소**는 `tailnets/<별칭>`의 `PAC_PROXY`입니다. 비우면 그 테일넷은 PAC에 들어가지 않습니다.
- **파드가 내려가 있을 때**: 테일넷 파드가 멈춰도 마지막 내용이 24시간 남아 규칙이 유지됩니다. PAC 주소 자체에 닿지 않으면(클러스터 정지, 개인 테일넷 연결 끊김) OS는 모든 주소를 직접 보내므로 대상 테일넷의 주소는 열리지 않습니다.

```bash
curl -s https://tailnet-proxy.<개인 테일넷>.ts.net/proxy.pac          # 현재 규칙
sudo k3s kubectl -n tailnet-proxy logs deploy/tailnet-proxy-armydev -c pac-fragment
```

PAC는 `PROXY`(HTTP 프록시)로 답합니다. 같은 1055 포트가 받고, 이름은 프록시가 풉니다. 브라우저는 PAC를 몇 분간 캐시합니다.

## 테일넷 추가

1. `apps/tailnet-proxy/tailnets/armydev/`를 `tailnets/<별칭>/`으로 복사하고 `nameSuffix`, `app.kubernetes.io/instance`, `TS_HOSTNAME`, `tailscale.com/hostname`, `PAC_PROXY`를 바꿉니다. 별칭은 PVC 이름이 되므로 나중에 바꾸면 다시 로그인해야 합니다.
2. `apps/tailnet-proxy/kustomization.yaml`의 `resources`에 한 줄을 넣습니다.
3. `python3 scripts/check_gitops.py`를 실행하고 PR을 올립니다. 배포되면 위의 "처음 로그인"을 합니다.

포트는 모든 테일넷이 1055이고 이름으로 구분합니다. 개인 테일넷 정책은 태그가 같으므로 바꿀 것이 없습니다.

## 개인 테일넷에 올리지 않기

어떤 테일넷을 이 PC에서만 쓰려면 개인 테일넷 대신 WSL의 `127.0.0.1`로 엽니다. Windows의 `localhost`는 WSL에서 listen 중인 소켓에만 닿고 K3s Service 포트에는 닿지 않으므로, systemd 소켓이 Service의 고정 ClusterIP로 넘깁니다.

1. `tailnets/<별칭>/kustomization.yaml`에서 `components`를 빼고 Service에 ClusterIP를 고정합니다. 동적 할당과 겹치지 않게 `10.43.0.x`에서 고릅니다.

   ```yaml
   patches:
     - target:
         kind: Service
         name: tailnet-proxy
       patch: |-
         - op: add
           path: /spec/clusterIP
           value: 10.43.0.56
   ```

2. `ansible/inventory/wsl.yml`의 `tailnet_proxy_local_listeners`에 `{ name: <별칭>, port: 1056, cluster_ip: 10.43.0.56 }`을 넣고 `prepare-host.yml`을 실행합니다. 포트는 테일넷마다 다르게 잡습니다.
3. Windows와 WSL 모두 `127.0.0.1:1056`을 프록시로 씁니다. `PAC_PROXY`도 `127.0.0.1:1056`으로 두면 PAC가 이 PC에서만 그 테일넷으로 보냅니다.

`components`를 남기고 ClusterIP만 고정하면 두 경로를 함께 씁니다. 이미 만들어진 Service의 ClusterIP는 바꿀 수 없으므로, 나중에 고정하려면 Service를 지우고 다시 만듭니다. 목록에서 뺀 테일넷의 `home-server-tailnet-proxy-<별칭>.socket`과 `.service`는 손으로 지웁니다.

## 운영

- **키 만료**: 노드 키는 대상 테일넷의 설정대로 만료됩니다(기본 180일). 만료되면 파드를 재시작하고 "처음 로그인"을 다시 합니다. 대상 테일넷 관리자가 이 기기의 키 만료를 끌 수도 있습니다.
- **백업**: `tailnet-proxy-<별칭>` PVC에는 대상 테일넷의 노드 키가 들어 있고 local-path 백업에 포함됩니다.
- **테일넷 제거**: 대상 테일넷 관리 콘솔에서 기기를 지우고, `resources`에서 줄을 뺀 뒤 PVC를 손으로 지웁니다. PVC는 Argo CD가 지우지 않습니다.

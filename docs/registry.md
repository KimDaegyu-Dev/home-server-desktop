# 레지스트리: Hauler와 zot

K3s가 받는 모든 이미지는 이 호스트의 zot 레지스트리(`127.0.0.1:5000`)를 거칩니다. zot은 클러스터 밖에서 systemd로 돌기 때문에 K3s보다 먼저 뜹니다. Hauler는 외부 이미지와 차트를 받아 zot에 넣고, 같은 내용을 파일 하나(haul)로 내보냅니다.

```text
hauler/manifest.yaml (scripts/gen_hauler_manifest.py가 생성)
  └─ hauler store sync ─> /var/lib/home-server-desktop/hauler/store ─> haul-<날짜>.tar.zst
                              └─ hauler store copy ─> zot
scripts/build-*.sh (buildah push) ───────────────────> zot
/etc/rancher/k3s/registries.yaml: 모든 레지스트리를 zot으로 미러 ─> 파드
```

Hauler는 이미지를 레지스트리 호스트 없이 넣습니다(`docker.io/library/busybox:1` → `library/busybox:1`). K3s 미러가 묻는 경로와 같습니다. 그래서 서로 다른 레지스트리의 같은 경로·태그는 함께 둘 수 없고, 생성기가 그런 경우 실패합니다. 로컬 빌드 이미지 `localhost/home-server/<이름>`은 `home-server/<이름>`으로 들어갑니다.

## 파일

| 파일 | 내용 |
| --- | --- |
| `versions.yml`의 `zot`, `hauler` | 버전과 바이너리 sha256 |
| `files/etc/zot/config.json` | zot 설정. 호스트의 같은 경로에 그대로 복사됩니다 |
| `files/etc/systemd/system/zot.service` | zot unit |
| `files/etc/rancher/k3s/registries.yaml` | K3s 미러 설정 |
| `hauler/manifest.yaml` | 받을 이미지·차트·파일 목록. 생성물이므로 직접 고치지 않습니다 |
| `hauler/extra-images.txt` | 매니페스트에 이름이 없는 이미지(오퍼레이터가 띄우는 것, 다른 저장소가 배포하는 것) |

zot 설정의 `retention` 정책은 지우지 않습니다. 없으면 zot이 태그 없이 digest로만 넣은 이미지(예: `ai-memory@sha256:…`)를 `gcDelay` 뒤에 삭제합니다.

## 설치

```bash
ansible-playbook ansible/playbooks/install-registry.yml   # zot, Hauler
sudo bash scripts/registry-sync.sh                        # zot 채우기
ansible-playbook ansible/playbooks/install-k3s.yml        # registries.yaml. 바뀌면 K3s를 재시작합니다
```

새로 설치할 때는 `prepare-host.yml` 다음, `install-k3s.yml` 앞에 둡니다.

Docker Hub는 로그인하지 않은 요청을 제한합니다. `registry-sync.sh`가 `TOOMANYREQUESTS`로 멈추면 `sudo hauler login docker.io -u <계정>` 뒤에 다시 실행합니다. 받은 것은 건너뜁니다.

### 이미 돌고 있는 클러스터에 넣을 때

1. `install-registry.yml`, `registry-sync.sh`를 실행합니다. 여기까지는 K3s를 건드리지 않습니다.
2. `sudo bash scripts/registry-seed-local.sh`: K3s에 이미 있는 `localhost/home-server/*` 이미지를 zot에 올립니다(Snowball처럼 다른 저장소에서 빌드한 것 포함).
3. `sudo python3 scripts/check_registry_coverage.py`: 돌고 있는 파드의 이미지 중 zot에 없는 것을 나열합니다. 나온 것은 `hauler/extra-images.txt`에 넣고 생성과 sync를 다시 합니다.
4. `install-k3s.yml`을 실행합니다. `registries.yaml`이 들어가고 K3s가 재시작합니다(API가 잠시 멈추고 파드는 계속 돕니다).

이 단계까지는 zot에 없는 이미지를 K3s가 원래 레지스트리에서 받습니다.

## zot만 쓰게 하기

인벤토리의 `registry_strict: true`는 K3s에 `disable-default-registry-endpoint`를 넣어, zot에 없는 이미지는 받지 못하게 합니다. 목록에서 빠진 이미지가 바로 드러나므로 `hauler/manifest.yaml`이 실제와 어긋나지 않습니다. `check_registry_coverage.py`가 0개를 보고한 뒤에 켜고 `install-k3s.yml`을 다시 실행합니다.

## 목록 바꾸기

카탈로그나 `versions.yml`, `apps/`·`infra/`의 이미지를 바꾸면 목록도 다시 만듭니다. `scripts/check_gitops.py`가 어긋난 목록을 잡습니다.

```bash
python3 scripts/gen_hauler_manifest.py    # PyYAML, helm, 인터넷 필요
sudo bash scripts/registry-sync.sh
```

생성기는 차트를 카탈로그의 values로 렌더링해 이미지를 찾습니다. 태그나 digest가 없는 이미지는 `WARN  not pinned`로 알립니다.

Sync는 더하기만 합니다. 목록에서 뺀 이미지는 store와 zot에 남습니다. 비우려면 zot을 멈추고 `/var/lib/home-server-desktop/zot`과 `hauler/store`를 지운 뒤 sync와 `build-*.sh`를 다시 실행합니다.

## 로컬 빌드 이미지

`scripts/build-*.sh`는 `k3s ctr images import` 대신 zot에 push합니다. 같은 태그를 다시 빌드하면(`--force`) K3s가 이미 받은 사본을 계속 쓰므로, 스크립트가 그 사본을 지웁니다.

## 인터넷 없이 다시 세우기

`sudo bash scripts/registry-sync.sh --haul <폴더>`가 `haul-<날짜>.tar.zst`를 만듭니다. 새 호스트에서는 `hauler store load --filename <파일>` 뒤에 `hauler store copy --plain-http registry://127.0.0.1:5000`으로 zot을 채웁니다. K3s 설치 스크립트와 바이너리, Argo CD 설치 매니페스트도 haul에 들어 있습니다(`hauler store extract`).

아직 haul만으로는 다시 세울 수 없습니다.

- Argo CD가 차트를 원래 저장소에서 받습니다. 차트는 zot의 `hauler/<차트>`에 들어 있지만 카탈로그의 `repoURL`은 바꾸지 않았습니다.
- Ansible이 K3s 설치 스크립트, Argo CD 매니페스트, zot·Hauler 바이너리를 인터넷에서 받습니다.
- `build-*.sh`가 기반 이미지와 패키지를 인터넷에서 받습니다. 빌드한 이미지는 haul에 없습니다.

## 확인

```bash
systemctl status zot
curl -s http://127.0.0.1:5000/v2/_catalog
```

zot 화면은 `http://127.0.0.1:5000`입니다(호스트 안에서만 열림). `scripts/check-after-boot.sh`가 zot 상태를 함께 봅니다.

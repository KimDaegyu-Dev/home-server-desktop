# Home Server Desktop

WSL2 Ubuntu의 단일 노드 K3s 홈서버를 Ansible과 Argo CD로 재현합니다. Linux로 옮길 때는 이 저장소를 fork합니다.

## 원칙

- Ansible은 Ubuntu 호스트 준비, 레지스트리(zot)와 K3s 설치, Argo CD 부트스트랩을 담당합니다.
- K3s는 이미지를 호스트의 zot에서 받습니다. Hauler가 외부 이미지와 차트를 zot에 넣습니다.
- Argo CD는 `clusters/wsl`의 Application of Applications를 따라 배포합니다.
- Vault는 K3s 안에 설치하고 VSO로 Secret을 만듭니다.
- Tailscale Operator Ingress로 tailnet HTTPS 접근을 제공합니다.
- 비밀값, Vault 초기화 키, 토큰, kubeconfig, `.env`는 커밋하지 않습니다.

## 설치

WSL2에서 systemd를 켜고 Ubuntu에서 실행합니다.

```bash
sudo apt-get update
sudo apt-get install -y python3-venv git
git clone https://github.com/KimDaegyu-Dev/home-server-desktop.git ~/src/home-server-desktop
cd ~/src/home-server-desktop
python3 -m venv .venv
. .venv/bin/activate
python -m pip install --requirement ansible/requirements.txt
ansible-playbook -i ansible/inventory/wsl.yml ansible/playbooks/prepare-host.yml
ansible-playbook -i ansible/inventory/wsl.yml ansible/playbooks/install-registry.yml
sudo bash scripts/registry-sync.sh
ansible-playbook -i ansible/inventory/wsl.yml ansible/playbooks/install-k3s.yml
ansible-playbook -i ansible/inventory/wsl.yml ansible/playbooks/bootstrap-argocd.yml
```

이어지는 Vault 초기화와 SSO 설정은 [`docs/setup-wsl.md`](docs/setup-wsl.md), [`docs/vault.md`](docs/vault.md)를 따릅니다.
Kanzo 이미지는 [kanzo-platform](https://github.com/KimDaegyu-Dev/kanzo-platform)에서 빌드합니다.

## 구조

```text
ansible/       WSL 호스트 준비, 레지스트리와 K3s 설치, Argo CD 부트스트랩
files/         호스트에 그대로 복사하는 파일(설치되는 경로와 같은 위치)
hauler/        zot에 넣을 이미지와 차트 목록
clusters/wsl/  root Application, ApplicationSet, 앱 정의
apps/          서비스 매니페스트
infra/         자격 증명, Ingress, 관측 리소스
images/        로컬 빌드 이미지
scripts/       빌드, Vault 설정, 점검, 백업
docs/          설치와 운영 문서
```

## 운영

| 하는 일 | 명령 |
|---|---|
| 재부팅 후 점검 | `sudo bash scripts/check-after-boot.sh` |
| 커밋 전 검사 | `python3 scripts/check_gitops.py` |
| 레지스트리 채우기, 목록 갱신 | [`docs/registry.md`](docs/registry.md) |
| 비밀 보기, 고치기, Vault에서 옮기기 | [`docs/secrets.md`](docs/secrets.md) |
| 백업 | [`docs/backup-restore.md`](docs/backup-restore.md) |
| 로그인과 기본 점검 | [`docs/service-checks.md`](docs/service-checks.md) |

재부팅하면 Vault를 손으로 unseal해야 합니다.

저장소 변경 규칙은 [`AGENT.md`](AGENT.md)에 있습니다.

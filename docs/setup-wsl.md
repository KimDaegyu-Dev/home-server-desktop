# WSL2 Ubuntu 재현 절차

## Windows 준비

1. WSL2에 Ubuntu 24.04 LTS를 설치합니다.
2. 저장소의 [`wsl/.wslconfig`](../wsl/.wslconfig)를 `%UserProfile%\.wslconfig`에 반영합니다. 이 파일은 모든 WSL2 배포판에 적용되므로 기존 설정이 있으면 덮어쓰지 말고 `[wsl2]`, `[experimental]` 키를 병합합니다. 변경은 `wsl --shutdown` 뒤에 적용됩니다. 자세한 내용은 아래 [WSL 설정값](#wsl-설정값)을 봅니다.
3. Ubuntu에서 `/etc/wsl.conf`에 다음을 추가한 뒤 PowerShell에서 `wsl --shutdown`하고 다시 엽니다.

   ```ini
   [boot]
   systemd=true
   ```

## WSL 설정값

- **cgroup v2**: K3s 1.37에 필요합니다. 재시작 후 `stat -fc %T /sys/fs/cgroup` 출력이 `cgroup2fs`인지 확인합니다.
- **idle 종료**: `vmIdleTimeout=-1`이 VM idle timeout을 끕니다.
- **메모리와 디스크**: WSL VM을 `memory=64GB`, `swap=8GB`, `defaultVhdSize=200GB`로 설정합니다. `autoMemoryReclaim=gradual`은 쓰지 않는 파일 캐시를 Windows로 천천히 돌려줍니다. 이 제한은 Kubernetes 파드나 Strata 모델의 메모리를 따로 제한하지 않습니다.
- **MTU**: WSL 가상 NIC의 기본 MTU 1280에서는 중첩된 Tailscale 트래픽이 잘려 TLS handshake가 멈출 수 있습니다. `prepare-host.yml`이 `home-server-wsl-mtu.service`를 설치해 K3s 시작 전에 `eth0`을 1500으로 설정합니다. Windows `vEthernet (WSL)` MTU와 맞추면 Flannel이 파드 인터페이스에 1450을 할당합니다.

`wsl --shutdown`은 모든 WSL 배포판을 종료하므로 K3s를 점검할 수 있는 시간에 실행합니다. 재기동 후 Vault는 수동으로 unseal합니다.

## Ubuntu 설치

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

Argo CD가 Git의 root Application을 읽은 뒤 Vault Helm chart, VSO, Tailscale Operator, Ingress를 배포합니다. 최초 Vault 설정은 [`vault.md`](vault.md)의 Fresh setup 절차를 따릅니다. Tailscale 정책의 tag ownership은 [`networking-tailscale.md`](networking-tailscale.md)에 있습니다.

K3s는 WSL Ubuntu 내부 containerd를 사용합니다. Docker Desktop 이미지 캐시와 named volume은 자동 이동되지 않습니다. Docker Desktop이 꺼져 있어도 K3s bootstrap은 진행할 수 있습니다.

WSL VM이 정지되면 K3s와 클러스터가 함께 정지합니다. Windows가 WSL을 시작하도록 설정하지 않았다면 Ubuntu에서 다시 시작해야 합니다.

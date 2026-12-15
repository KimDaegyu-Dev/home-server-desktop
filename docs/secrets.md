# 비밀: SOPS와 age

비밀은 SOPS로 암호화해 Git에 둡니다. Argo CD가 디렉터리를 렌더링할 때 KSOPS로 복호화해 Kubernetes Secret으로 만듭니다. Git 밖에 있는 것은 age 키 파일 하나(`~/.config/sops/age/keys.txt`)뿐입니다. **이 키를 잃으면 어떤 비밀도 읽을 수 없으니 비밀번호 관리자에 사본을 둡니다.**

```text
<디렉터리>/secrets/<namespace>.<이름>.sops.yaml   암호화된 Secret (값만 암호화, 키 이름은 평문)
<디렉터리>/secret-generator.yaml                  KSOPS가 읽을 파일 목록
.sops.yaml                                        어떤 파일을 어떤 키로 암호화하는지
Secret argocd/sops-age                            Argo CD가 쓰는 age 키 (Git에 없음)
```

## 준비 (기기마다 한 번)

```bash
bash scripts/sops-setup.sh             # 키가 없으면 만들고, .sops.yaml과 git diff를 설정
bash scripts/sops-setup.sh --cluster   # 서버에서: Argo CD에 키를 넣음
```

키가 이미 있는 다른 기기에서는 `keys.txt`를 같은 경로에 복사한 뒤 실행합니다. 스크립트가 처음 실행될 때 `.sops.yaml`에 공개 키를 적으므로 그 변경을 커밋합니다.

## 쓰는 법

| 하는 일 | 명령 |
| --- | --- |
| 열어서 고치기 | `sops edit <파일>`: 평문으로 열리고 저장하면 다시 암호화됩니다 |
| 값 하나 바꾸기 | `sops set <파일> '["stringData"]["password"]' '"새 값"'` (값은 JSON) |
| 값 보기 | `sops decrypt <파일>` |
| 새 파일 | Secret을 `*.sops.yaml` 이름으로 쓰고 `sops encrypt -i <파일>`, 그리고 `secret-generator.yaml`의 `files`에 추가 |
| 바뀐 값 보기 | `git diff`: 이 기기에서는 복호화된 값으로 보입니다. GitHub PR 화면에는 암호문이 보입니다 |
| 어디 있는지 찾기 | 키 이름은 평문이라 `grep -r admin-password --include='*.sops.yaml' .` |

VS Code에서는 확장 `signageos.signageos-vscode-sops`가 암호화된 파일을 평문으로 열어 줍니다(dev-env의 공통 프로필에 있음). `sops`가 PATH에 있어야 합니다.

글자로 된 값은 `stringData`에 있어 열면 그대로 보입니다. 글자가 아닌 값만 `data`에 base64로 있습니다.

값을 바꿔 `main`에 병합하면 Argo CD가 Secret을 갱신합니다. **Secret이 바뀌어도 파드는 저절로 재시작하지 않습니다**(VSO의 `rolloutRestartTargets`가 하던 일). 환경 변수로 읽는 앱은 `kubectl rollout restart`를 해야 새 값을 씁니다.

`scripts/check_gitops.py`는 암호화되지 않은 `*.sops.yaml`을 잡습니다.

## Vault에서 옮기기

`scripts/vault_to_sops.py`가 `apps/`와 `infra/`의 VaultStaticSecret마다, VSO가 이미 만들어 둔 Kubernetes Secret을 읽어 같은 이름·네임스페이스·키로 암호화 파일을 쓰고, VaultStaticSecret을 파일에서 지웁니다. Vault는 읽지도 바꾸지도 않습니다. VSO가 넣는 `_raw` 키는 옮기지 않습니다.

1. `bootstrap-argocd.yml`을 다시 실행해 Argo CD에 KSOPS를 넣습니다. repo server가 재시작합니다.
2. 서버에서 `bash scripts/sops-setup.sh --cluster`.
3. 디렉터리 하나로 먼저 해 봅니다.

   ```bash
   python3 scripts/vault_to_sops.py --only infra/cluster-credentials           # 무엇이 바뀌는지만 표시
   python3 scripts/vault_to_sops.py --only infra/cluster-credentials --write
   git diff --stat && python3 scripts/check_gitops.py
   ```

4. 브랜치에 커밋하고 PR로 병합합니다. Argo CD가 Synced가 되고 앱이 로그인되는지 확인합니다([`service-checks.md`](service-checks.md)).
5. 나머지 디렉터리를 같은 방법으로 옮깁니다.

병합 직후 Secret이 잠깐 사라질 수 있습니다. VSO가 만든 Secret은 VaultStaticSecret의 소유라서, Argo CD가 VaultStaticSecret을 지우면 Kubernetes가 그 Secret도 지우고, Argo CD가 곧 다시 만듭니다. 돌고 있는 파드는 영향이 없지만 그 사이에 시작하는 파드는 한 번 실패할 수 있습니다. 이 동작은 클러스터에서 확인하지 않았습니다.

스크립트가 `MISSING`으로 알리는 것은 클러스터에 Secret이 없는 것이고, 그 VaultStaticSecret은 그대로 둡니다.

### 아직 Vault에 남는 것

- `VaultAuth`, `VaultConnection`, Vault와 VSO Application, `scripts/bootstrap-*-vault.sh`. 모든 Secret이 SOPS로 옮겨져 돌아가는 것을 확인한 뒤 따로 지웁니다.
- 부트스트랩 스크립트가 VSO를 거치지 않고 직접 만든 것(있다면). `kubectl get secrets -A`에서 `*.sops.yaml`에 없는 것을 확인합니다.

## 키 바꾸기, 기기 추가

`.sops.yaml`의 `age`에 공개 키를 쉼표로 더하고 파일마다 `sops updatekeys <파일>`을 실행합니다. 키를 바꿨으면 `sops-setup.sh --cluster`로 Argo CD의 키도 바꿉니다.

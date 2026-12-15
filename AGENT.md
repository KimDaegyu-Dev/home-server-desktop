# 저장소 규칙

WSL2 단일 노드 K3s 홈서버의 GitOps 저장소입니다. `main`에 push하면 Argo CD가 바로 배포하고 prune합니다.

## 배치

```text
ansible/            WSL 호스트 준비, 레지스트리와 K3s 설치, Argo CD 부트스트랩
files/<설치 경로>   호스트에 그대로 복사하는 파일
hauler/             zot에 넣을 이미지와 차트 목록(manifest.yaml은 생성물)
clusters/wsl/       root Application, ApplicationSet, 앱 정의(apps/catalog/*.yaml)
apps/<이름>/        사용하는 서비스의 매니페스트
infra/<이름>/       클러스터 공통 리소스(자격 증명, Ingress, 관측)
images/<이름>/      로컬에서 빌드하는 이미지
scripts/            빌드, Vault 설정, 점검, 백업
docs/               설치와 운영 문서
versions.yml        빌드와 부트스트랩이 읽는 버전
```

Helm chart로 설치하는 앱은 디렉터리 없이 카탈로그 파일에 values를 둡니다.
Kanzo는 별도 저장소 `kanzo-platform`에 있고, 여기에는 카탈로그 파일만 있습니다.

## 데이터를 지우지 않기

- ApplicationSet의 `preserveResourcesOnDeletion: true`를 유지합니다.
- PVC에는 `argocd.argoproj.io/sync-options: Prune=false,Delete=false`를 붙입니다.
- Application의 `metadata.name`, `clusters/wsl/apps`의 위치, 카탈로그 glob은 바꾸지 않습니다. 바꿔야 하면 백업부터 합니다.

## 작업 방식

- `main`에 직접 올리지 않고 브랜치와 PR을 씁니다.
- 평문 비밀값, age 키, Vault 초기화 키, 토큰, kubeconfig, `.env`는 커밋하지 않습니다. 비밀은 SOPS로 암호화한 `*.sops.yaml`로 둡니다([`docs/secrets.md`](docs/secrets.md)). Vault에서 옮기는 중이라, 아직 옮기지 않은 것은 Vault와 VSO가 전달합니다.
- 이미지와 chart 버전은 고정합니다. `latest`를 쓰지 않습니다.
- 호스트에 놓는 파일은 `files/` 아래 설치되는 경로에 실제 확장자로 둡니다. 플레이북이나 스크립트 안에 heredoc으로 쓰지 않습니다.
- 이미지나 chart 버전을 바꾸면 `python3 scripts/gen_hauler_manifest.py`로 `hauler/manifest.yaml`을 다시 만듭니다([`docs/registry.md`](docs/registry.md)).
- 변경 뒤에는 `python3 scripts/check_gitops.py`를 실행합니다.
- 로컬에서 확인한 것과 클러스터에서 확인하지 않은 것을 구분해서 보고합니다.

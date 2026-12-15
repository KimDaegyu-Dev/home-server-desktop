# 백업과 복구

GitOps 매니페스트는 클러스터 설정을 다시 만들지만 데이터 백업은 아닙니다. 클러스터는 단일 노드이고 PVC는 모두 그 노드의 local-path(`/var/lib/home-server-desktop/k3s-local-path`)에 있습니다. **백업 PVC도 같은 노드에 있으므로 노드 밖 백업이 아닙니다.** 디스크나 WSL 배포판을 잃으면 원본과 함께 사라집니다.

## 데이터별 백업 현황

| 데이터 | 위치 (PVC / namespace) | 백업 방법 | 보호되지 않는 것 |
| --- | --- | --- | --- |
| Vault (Raft) | Vault 차트 PVC 10Gi / `vault` | 예약 작업 없음. cold archive, 수동 Raft snapshot. 복원 `scripts/restore-vault-raft.sh` | 정기 snapshot, 노드 밖 사본. 남아 있는 마이그레이션 전 snapshot은 이후 변경을 담지 않음 |
| Authentik DB | PostgreSQL PVC 8Gi / `authentik` | cold archive만 | 자동 백업, DB dump |
| LiteLLM DB | PostgreSQL PVC 5Gi / `litellm` | cold archive만 | 자동 백업, DB dump |
| Langfuse | PostgreSQL 5Gi, ClickHouse 20Gi, Keeper 2Gi, Valkey 2Gi, SeaweedFS 5Gi / `langfuse` | cold archive만 | 자동 백업 |
| Prometheus, Grafana, Alertmanager | 20Gi, 5Gi, 2Gi / `monitoring` | cold archive만 | 자동 백업 |
| Graphiti 그래프 | `graphiti-db` / `graphiti` | CronJob `graphiti-backup` (매일 03:17, timeZone 미지정): RDB snapshot을 `graphiti-backups` PVC에 저장, 14일 후 삭제 | 노드 밖 사본, 복원 스크립트, `graphiti-model-cache`(다시 받을 수 있음) |
| Watch Skill | `watch-skill-data` / `watch-skill` | CronJob `watch-skill-backup` (매일 03:47 Asia/Seoul): `watch-skill-backups` PVC에 최대 2개, 14일 이내. 복원 `apps/watch-skill/restore-watch-skill.py` | 노드 밖 사본, `cache/`, `bin/`, `.env` |
| ai-memory | `ai-memory-data` / `ai-memory` | cold archive만 | 자동 백업 |
| MCPProxy (설정, 토큰) | `mcpproxy-data` / `mcp` | cold archive만 | 자동 백업 |
| Skillshare | `skillshare-data` / `mcp` | cold archive만 | 자동 백업 |
| Graphify | `graphify-data` / `graphify` | 고정 커밋에서 다시 생성 | 해당 없음 |
| Snowball 기록(작업 큐, 형식 경고, 인출 일정, 행동 기록) | `snowball-mongo-data` / `snowball` | cold archive만 | 자동 백업. 학습 자료 원본은 PVC가 아니라 호스트 폴더 `/mnt/c/GitHub/Snowball/content`에 있고 그 저장소의 git이 지킴 |
| Kanzo | [kanzo-platform](https://github.com/KimDaegyu-Dev/kanzo-platform) 참조 | kanzo-platform 참조 | 이 저장소에서는 확인하지 않음 |

SearXNG와 Agent Browser에는 PVC가 없습니다.

### 이 저장소의 어떤 작업도 다루지 않는 것

- K3s SQLite datastore, server token, secrets encryption 설정. K3s 상태를 복구하려면 datastore와 token을 함께 보관해야 합니다.
- Vault init 파일(unseal share) 등 클러스터 밖의 파일. [`vault.md`](vault.md)를 봅니다.
- 호스트에서 빌드한 `localhost/home-server/*` 이미지. `scripts/build-*.sh`로 다시 빌드합니다.
- zot 레지스트리와 Hauler store(`/var/lib/home-server-desktop/zot`, `hauler/`). `scripts/registry-sync.sh`와 `build-*.sh`로 다시 채웁니다([`registry.md`](registry.md)).
- 노드 밖 전송. 아래 archive와 중요한 백업 파일은 직접 다른 디스크나 NAS로 복사합니다.

## Cold archive

K3s와 컨테이너를 멈추고 local-path PVC 전체를 권한 0600의 압축 파일로 만듭니다. DB와 object store를 같은 시점에 복사하는 대신 클러스터 전체가 중단됩니다.

```bash
sudo /usr/local/bin/k3s-killall.sh
sudo bash scripts/backup-k3s-local-path.sh --destination /mnt/your-backup-drive/home-server-backups
sudo systemctl start k3s
```

`systemctl stop k3s`만으로는 파드 컨테이너가 계속 실행됩니다(K3s unit의 `KillMode=process`). 스크립트는 서비스 상태만 확인하므로 `k3s-killall.sh`를 먼저 실행해야 합니다. 이 archive의 복원 스크립트는 없고 복원 절차는 검증되지 않았습니다. 시작 후에는 Vault를 unseal하고 `sudo bash scripts/check-after-boot.sh`로 확인합니다.

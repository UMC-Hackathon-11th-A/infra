# infra
재판소 서비스 인프라 설정 레포지토리입니다.

백엔드(`server`, Spring Boot/Gradle)를 Docker 이미지로 빌드해 GitHub Actions로 EC2에 배포합니다. 프론트엔드는 이 파이프라인에 포함되지 않습니다.

## 파이프라인

```text
server PR (develop/main 대상)  →  테스트 + Docker 이미지 빌드 (푸시 X)
server main push / 수동 실행    →  테스트 + 이미지 빌드 → Docker Hub 푸시
                                 → EC2 로 deploy/ 복사 → deploy.sh (pull, up, 헬스체크, 실패 시 롤백)
```

```text
[EC2 · dopamin-court 네트워크]  :80  proxy(nginx)  ──►  backend:8080 (Spring Boot)  ──►  RDS (MySQL)
```

## 구조

| 경로 | 설명 |
| --- | --- |
| `.github/workflows/backend-deploy.yml` | 재사용 워크플로 (`workflow_call`). 빌드·푸시·배포 로직 전체 |
| `deploy/docker-compose.yml` | EC2에서 실행되는 proxy(nginx) + backend, `dopamin-court` 네트워크 |
| `deploy/nginx/default.conf` | proxy 설정: 80 → backend:8080, `/proxy-health` 헬스체크 |
| `deploy/deploy.sh` | EC2에서 실행: 이미지 교체, 헬스체크, 실패 시 직전 이미지로 롤백 |
| `deploy/.env.example` | 앱 환경변수 예시 (RDS 접속정보 등) |
| `scripts/ec2-setup.sh` | EC2 최초 세팅: Docker/Compose 설치, 스왑 2G, 배포 폴더 생성 |
| `templates/backend/` | server 레포에 추가할 `Dockerfile`, `.dockerignore`, 호출 워크플로 |

> 재사용 워크플로와 `deploy/` 파일은 **infra `main` 브랜치** 기준으로 사용됩니다. infra 변경은 `develop` → `main` 병합 후 반영됩니다.

## 설정 순서

### 1. AWS

1. **EC2** (Ubuntu 24.04 권장, t3.small 이상 권장 / t3.micro는 스왑 필수)
   - 탄력적 IP 연결
   - 보안그룹 인바운드: `80` (0.0.0.0/0), `22` (GitHub Actions에서 SSH 접속하므로 0.0.0.0/0 필요, 키 인증만 허용)
2. **RDS** (MySQL)
   - 보안그룹 인바운드: `3306` 을 **EC2 보안그룹**에서만 허용
3. EC2 접속 후 세팅 스크립트 실행

   ```bash
   curl -fsSLO https://raw.githubusercontent.com/UMC-Hackathon-11th-A/infra/main/scripts/ec2-setup.sh
   sudo bash ec2-setup.sh            # 기본: 현재 사용자, ~/app
   ```

4. `~/app/.env` 작성 (`deploy/.env.example` 참고) — 또는 아래 `APP_ENV` 시크릿 사용

### 2. Docker Hub

- 이미지 레포 `dopamine-server` 생성 (private 권장)
- **Account Settings → Personal access tokens** 에서 Read & Write 토큰 발급

### 3. server 레포 GitHub Secrets

**Settings → Secrets and variables → Actions** (server 레포 또는 Organization)

| 이름 | 값 |
| --- | --- |
| `DOCKERHUB_USERNAME` | Docker Hub 사용자명 |
| `DOCKERHUB_TOKEN` | Docker Hub 액세스 토큰 |
| `EC2_HOST` | EC2 탄력적 IP |
| `EC2_USER` | `ubuntu` (Amazon Linux는 `ec2-user`) |
| `EC2_SSH_KEY` | EC2 키페어 `.pem` 파일 전체 내용 |
| `APP_ENV` | (선택) `.env` 전체 내용. 있으면 배포 때마다 EC2 `.env` 를 덮어씀 |

### 4. server 레포 파일 추가

`templates/backend/` 의 파일을 server 레포 루트에 같은 경로로 추가합니다.

- `Dockerfile`
- `.dockerignore`
- `.github/workflows/backend-ci-cd.yml`

### 5. 배포

server `main` 에 push(= develop → main PR 병합)하면 자동 배포됩니다. Actions 탭에서 `workflow_dispatch` 로 수동 실행도 가능합니다.

## 재사용 워크플로 입력값

| 입력 | 기본값 | 설명 |
| --- | --- | --- |
| `deploy` | `true` | `false` 면 테스트·빌드만 |
| `image-name` | `dopamine-server` | `<DOCKERHUB_USERNAME>/<image-name>` |
| `java-version` | `21` | |
| `run-tests` | `true` | |
| `dockerfile` | `Dockerfile` | |
| `platform` | `linux/amd64` | t4g(Graviton)는 `linux/arm64` |
| `infra-ref` | `main` | `deploy/` 를 가져올 infra ref |
| `deploy-dir` | `app` | EC2 배포 폴더 (홈 기준) |
| `health-path` | `/` | 5xx·연결 실패가 아니면 정상. actuator 도입 시 `/actuator/health` |

## 운영

```bash
cd ~/app
docker compose --env-file .deploy.env ps
docker compose --env-file .deploy.env logs -f backend
cat .deploy.env          # 현재 배포된 이미지 태그(커밋 SHA)
```

수동 롤백: `.deploy.env` 의 `BACKEND_IMAGE` 를 이전 SHA 태그로 바꾸고 `docker compose --env-file .deploy.env up -d`.

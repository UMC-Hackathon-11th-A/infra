# infra
재판소 서비스 인프라 설정 레포지토리입니다.

백엔드(`server`, Spring Boot 4 / Gradle / Java 21)를 Docker 이미지로 빌드하고, GitHub Actions로 AWS EC2에 배포합니다. 프론트엔드는 이 파이프라인에 포함되지 않습니다.

> 이 레포는 공개 저장소입니다. IP, RDS 엔드포인트, 비밀번호, 키 등 실제 값은 커밋하지 말고 GitHub Secrets 또는 EC2의 `.env` 에만 둡니다.

## 목차

1. [아키텍처](#1-아키텍처)
2. [AWS 리소스](#2-aws-리소스)
3. [CI/CD 파이프라인](#3-cicd-파이프라인)
4. [저장소 구조](#4-저장소-구조)
5. [최초 배포 절차](#5-최초-배포-절차)
6. [HTTPS 적용 (도메인 + certbot)](#6-https-적용-도메인--certbot)
7. [운영](#7-운영)
8. [재사용 워크플로 입력값](#8-재사용-워크플로-입력값)
9. [문제 해결](#9-문제-해결)

---

## 1. 아키텍처

```text
                         ┌──────────────── EC2 (dopamin-ec2) ────────────────┐
Client ──► 탄력적 IP :80/:443 ──►  proxy (nginx)  ──►  backend:8080 (Spring Boot) ──► RDS MySQL (database-dopamin)
                         │        └──── Docker 네트워크: dopamin-court ────┘   │      (VPC 내부 전용)
                         └───────────────────────────────────────────────────┘
```

- `proxy` 만 외부 포트(80, 443)를 엽니다. `backend` 는 `dopamin-court` 네트워크 안에서만 접근됩니다.
- RDS는 퍼블릭 액세스가 꺼져 있어 같은 VPC의 EC2에서만 접속됩니다.

## 2. AWS 리소스

> 이 계정은 조직 정책(SCP)으로 **시드니(`ap-southeast-2`) 리전만** 사용할 수 있습니다. 다른 리전에서는 리소스가 생성·조회되지 않습니다.

| 리소스 | 이름 | 사양 |
| --- | --- | --- |
| EC2 | `dopamin-ec2` | `t3.small` (2 vCPU, 2 GiB), x86_64, Ubuntu 26.04, gp3 20GB, 스왑 2GB, IMDSv2 필수 + hop limit 1 |
| RDS | `database-dopamin` | MySQL 8.4, `db.t4g.micro`, Single-AZ, gp2 30GB, 퍼블릭 액세스 꺼짐 |
| 키페어 | `dopamin` | EC2 SSH 접속 및 GitHub Actions 배포용 |
| 보안그룹 | `default` | 22, 80, 443 (0.0.0.0/0) + 같은 그룹 내부 전체 허용 (EC2 ↔ RDS) |
| 탄력적 IP | `dopamin-eip` | DNS·HTTPS·`EC2_HOST` 용 고정 IP |

보안 메모

- EC2 인스턴스 역할(`AWSEC2RoleforDefaultAWSServiceAccess`)은 조직 기본 역할로 S3·DynamoDB·SQS 등 넓은 권한을 가집니다. 백엔드는 AWS 자격 증명이 필요 없으므로 **IMDS hop limit 을 1로 설정해 컨테이너에서 역할 자격 증명에 접근하지 못하게** 했습니다 (호스트의 SSM 에이전트는 정상 동작).
- 컨테이너에서 AWS API 가 필요해지면 hop limit 을 2로 올리기 전에 필요한 권한만 가진 별도 방식을 먼저 검토합니다.

예상 비용 (온디맨드, 월 730시간): EC2 약 $19.3 + RDS 약 $22.4 + 퍼블릭 IPv4 약 $3.7 + EBS 약 $1.9 ≈ **월 $47** (무료 플랜 크레딧에서 차감).

## 3. CI/CD 파이프라인

```text
server PR (develop/main 대상)
  └─ 테스트 + Docker 이미지 빌드 (푸시·배포 없음)

server develop push (작업 브랜치 → develop 병합) / 수동 실행(workflow_dispatch)
  ├─ build  : Gradle 테스트·빌드 → bootJar → Docker 이미지 → GHCR 푸시 (<sha>, latest)
  └─ deploy : infra develop 의 deploy/ 를 EC2 ~/app 으로 복사 (SCP)
              → deploy.sh 실행 (SSH)
                 ├─ docker compose pull / up -d
                 ├─ http://localhost/ 헬스체크 (5xx·연결 실패가 아니면 정상)
                 └─ 실패 시 직전 이미지로 롤백 후 워크플로 실패 처리
```

- 실제 로직은 이 레포의 재사용 워크플로 `.github/workflows/backend-deploy.yml` 에 있고, server 레포에는 호출용 워크플로 하나만 둡니다.
- server 레포는 이 워크플로를 `@develop` 으로 참조합니다. **infra 변경은 `develop` 에 병합되는 즉시 다음 배포부터 반영됩니다.**
- 같은 레포의 배포는 동시에 하나만 실행됩니다 (`concurrency`).

## 4. 저장소 구조

| 경로 | 설명 |
| --- | --- |
| `.github/workflows/backend-deploy.yml` | 재사용 워크플로 (`workflow_call`): 빌드·푸시·배포 |
| `.github/workflows/infra-lint.yml` | infra PR 검증: actionlint, shellcheck, `docker compose config` |
| `deploy/docker-compose.yml` | EC2에서 실행: `proxy` + `backend` (+ 인증서 발급용 `certbot`), `dopamin-court` 네트워크 |
| `deploy/nginx/default.conf` | proxy 설정 (HTTP): 80 → backend:8080, `/proxy-health`, ACME 인증 경로 |
| `deploy/nginx/https.conf` | proxy 설정 (HTTPS): `api.umc-dopamine-a.p-e.kr`, 80 → 443 리다이렉트. 인증서가 있으면 `deploy.sh` 가 자동 선택 |
| `deploy/deploy.sh` | EC2에서 실행: 이미지 교체, 헬스체크, 실패 시 롤백 |
| `deploy/certbot-renew.sh` | EC2 cron용 인증서 갱신 스크립트 |
| `deploy/.env.example` | 앱 환경변수 예시 (RDS 접속정보, JVM 옵션) |
| `scripts/ec2-setup.sh` | EC2 최초 세팅: Docker/Compose 설치, 스왑 2G, `~/app` 생성 |
| `templates/backend/` | server 레포에 추가할 `Dockerfile`, `.dockerignore`, 호출 워크플로 |

EC2의 `~/app` 에는 배포 때마다 `deploy/` 내용이 복사되며, 다음 파일은 EC2에만 존재합니다.

| 파일 | 설명 |
| --- | --- |
| `.env` | 앱 환경변수 (직접 작성 또는 `APP_ENV` 시크릿) |
| `.deploy.env` | 현재 배포된 이미지와 nginx 설정 (`BACKEND_IMAGE=…`, `NGINX_CONF=default.conf 또는 https.conf`) |
| `.deploy.env.prev` | 직전 배포 이미지 (롤백용) |
| `certbot/` | 발급된 인증서와 ACME 웹루트 |

## 5. 최초 배포 절차

한 번만 하면 되는 작업입니다. 이후에는 server `develop` 에 병합하면 자동으로 배포됩니다.

### 5.1. 탄력적 IP 할당

EC2의 기본 퍼블릭 IP는 인스턴스를 중지·시작하면 바뀝니다. DNS와 GitHub Secret(`EC2_HOST`)에 쓸 고정 IP를 먼저 연결합니다.

1. EC2 콘솔 → **탄력적 IP** → **탄력적 IP 주소 할당**
2. 할당된 IP 선택 → **작업 → 탄력적 IP 주소 연결** → 인스턴스 `dopamin-ec2`

> 인스턴스에 연결하지 않은 탄력적 IP도 시간당 과금됩니다. 사용하지 않으면 **연결 해제 후 릴리스**합니다.

### 5.2. EC2 세팅

`dopamin` 키로 SSH 접속합니다 (또는 EC2 콘솔의 **Session Manager**로 접속 후 `sudo -iu ubuntu`).

```bash
ssh -i dopamin.pem ubuntu@<탄력적 IP>
```

세팅 스크립트를 실행합니다. Docker Engine·Compose 설치, 스왑 2G 생성, `~/app` 생성을 합니다.

```bash
curl -fsSLO https://raw.githubusercontent.com/UMC-Hackathon-11th-A/infra/develop/scripts/ec2-setup.sh
sudo bash ec2-setup.sh
exit   # docker 그룹 적용을 위해 재접속
```

### 5.3. DB 스키마 생성

DB 이름은 `dopamine` 으로 고정합니다. 서버 코드의 기본값(`project_db`)과 다르므로 `SPRING_DATASOURCE_URL` 에 반드시 적습니다.

따로 만들 필요는 없습니다. URL 에 `createDatabaseIfNotExist=true` 가 있어 앱이 첫 기동 때 마스터 계정(`dopamin`)으로 DB 를 만들고, 테이블은 JPA(`ddl-auto: update`)가 만듭니다. 이렇게 만든 DB 는 RDS 기본값인 `utf8mb4` / `utf8mb4_0900_ai_ci` 를 씁니다.

collation 을 `utf8mb4_unicode_ci` 로 정확히 맞추려면 첫 배포 전에 직접 만듭니다 (EC2 또는 접속이 허용된 PC에서).

```bash
docker run --rm -it mysql:8.4 \
  mysql -h <RDS_ENDPOINT> -u dopamin -p \
  -e "CREATE DATABASE IF NOT EXISTS dopamine CHARACTER SET utf8mb4 COLLATE utf8mb4_unicode_ci;"
```

### 5.4. 앱 환경변수 (`.env`)

다음 중 하나를 선택합니다.

- **EC2에 직접 작성:** `~/app/.env` 를 `deploy/.env.example` 형식으로 작성
- **GitHub Secret 사용:** `.env` 전체 내용을 server 레포 Secret `APP_ENV` 에 저장 → 배포 때마다 EC2 `.env` 를 덮어씀
- 값에 `!`, `$` 같은 특수문자가 있으면 작은따옴표로 감쌉니다 (`$` 는 docker compose 가 변수로 해석).
- `JWT_SECRET` 은 `openssl rand -base64 48` 등으로 만든 32바이트 이상 임의 문자열입니다.
- Secret 은 부분 수정이 안 되고 전체가 교체됩니다. gh CLI 를 쓰면 값이 화면에 나오지 않게 파일로 넣을 수 있습니다: `gh secret set APP_ENV -R UMC-Hackathon-11th-A/server < app.env`

```dotenv
SPRING_PROFILES_ACTIVE=prod
SPRING_DATASOURCE_URL=jdbc:mysql://<RDS_ENDPOINT>:3306/dopamine?createDatabaseIfNotExist=true&serverTimezone=Asia/Seoul&characterEncoding=UTF-8
SPRING_DATASOURCE_USERNAME=dopamin
SPRING_DATASOURCE_PASSWORD='<비밀번호>'
JWT_SECRET='<32바이트 이상 임의 문자열>'
JAVA_OPTS=-Xms256m -Xmx768m
```

### 5.5. 이미지 레지스트리 (GHCR)

이미지는 GitHub Container Registry(`ghcr.io/umc-hackathon-11th-a/dopamine-server`)에 올립니다. 별도 계정이나 토큰 없이 워크플로의 `GITHUB_TOKEN` 으로 푸시·풀합니다.

- server 호출 워크플로에 `permissions: { contents: read, packages: write }` 가 있어야 합니다 (템플릿에 포함).
- 첫 배포 때 패키지가 자동으로 만들어지고, 이미지 라벨(`org.opencontainers.image.source`)로 server 레포에 연결되어 레포 권한을 따릅니다.
- EC2 는 배포 잡의 단기 토큰으로 로그인해 pull 한 뒤 바로 로그아웃합니다. EC2 에 레지스트리 자격 증명이 남지 않습니다.
- 조직 설정에서 패키지 생성이 막혀 있으면 Organization **Settings → Packages** 에서 허용해야 합니다.

### 5.6. server 레포 GitHub Secrets

server 레포 **Settings → Secrets and variables → Actions** (또는 Organization Secrets). 레지스트리용 시크릿은 필요 없습니다.

| 이름 | 값 |
| --- | --- |
| `EC2_HOST` | 탄력적 IP |
| `EC2_USER` | `ubuntu` |
| `EC2_SSH_KEY` | `dopamin.pem` 파일 전체 내용 (`-----BEGIN ... KEY-----` 포함) |
| `APP_ENV` | (선택) 5.4의 `.env` 전체 내용 |

### 5.7. server 레포 파일 추가

`templates/backend/` 의 파일을 server 레포 루트의 같은 경로에 추가합니다 (server 레포 작업 브랜치 → `develop` PR).

| 파일 | 설명 |
| --- | --- |
| `Dockerfile` | `eclipse-temurin:21-jre` 기반, `build/app.jar` 실행 |
| `.dockerignore` | `build/app.jar` 만 빌드 컨텍스트에 포함 |
| `.github/workflows/backend-ci-cd.yml` | infra 재사용 워크플로 호출 |

> 아직 server의 DataSource 자동 설정이 꺼져 있습니다. DB 설정을 켜면 CI의 `contextLoads` 테스트가 DB 없이 실패하므로, 테스트용 H2 프로파일이나 Testcontainers를 함께 준비해야 합니다.

### 5.8. 배포 및 확인

1. infra 작업 브랜치 → `develop` 병합 (재사용 워크플로와 `deploy/` 반영)
2. server 작업 브랜치 → `develop` 병합, 또는 server Actions 탭에서 **Backend CI/CD → Run workflow**
3. 확인

   ```bash
   curl http://<탄력적 IP>/proxy-health   # ok  → proxy 정상
   curl -i http://<탄력적 IP>/            # backend 응답 (404여도 backend 가 떠 있으면 정상)
   ```

## 6. HTTPS 적용 (도메인 + certbot)

API 도메인은 `api.umc-dopamine-a.p-e.kr` 입니다 (내도메인.한국, A 레코드 → 탄력적 IP). 보안그룹은 이미 80, 443이 열려 있습니다.

**동작 방식:** `deploy.sh` 가 EC2의 `certbot/conf/renewal/<도메인>.conf` 를 찾으면 nginx 를 `https.conf` 로, 없으면 `default.conf`(HTTP 전용)로 띄웁니다. 그래서 인증서 발급 전후 모두 배포가 깨지지 않고, 발급 후 다음 배포부터 HTTPS 가 켜집니다.

- `https.conf`: 80 은 ACME 인증·`/proxy-health` 만 남기고 나머지는 `https://<도메인>` 으로 301, 443 은 backend 로 프록시
- 헬스체크: HTTPS 일 때 EC2 안에서 `https://<도메인>` 으로 접속해 인증서까지 함께 확인합니다.
- 도메인을 바꾸면 `https.conf` 의 도메인과 `deploy.sh` 의 `API_DOMAIN` 기본값을 함께 바꿉니다.

1. **DNS 확인**

   ```bash
   nslookup api.umc-dopamine-a.p-e.kr   # 탄력적 IP 가 나와야 함
   ```

2. **인증서 발급 (EC2, 최초 1번):** HTTP 설정이 `/.well-known/acme-challenge/` 를 제공하므로 웹루트 방식으로 발급합니다. 먼저 staging 으로 시험한 뒤 실제 발급합니다.

   ```bash
   cd ~/app
   # 시험 (발급 한도에 포함되지 않음)
   docker compose --env-file .deploy.env --profile certbot run --rm certbot certonly --staging --dry-run \
     --webroot -w /var/www/certbot -d api.umc-dopamine-a.p-e.kr --register-unsafely-without-email --agree-tos
   # 실제 발급
   docker compose --env-file .deploy.env --profile certbot run --rm certbot certonly \
     --webroot -w /var/www/certbot -d api.umc-dopamine-a.p-e.kr --register-unsafely-without-email --agree-tos
   ```

   - 내도메인.한국의 공용 도메인(`p-e.kr`, `kro.kr` 등)은 Public Suffix List 에 없어 Let's Encrypt 의 도메인당 주 50개 발급 한도를 다른 사용자와 함께 씁니다 (`kro.kr` 은 실제로 한도에 걸려 `p-e.kr` 로 옮김). `too many certificates` 로 거부되면 며칠 뒤 다시 하거나, 다른 ACME CA(예: ZeroSSL, `--server https://acme.zerossl.com/v2/DV90` + EAB 키)로 발급합니다.
   - 이메일 없이 등록하면 만료 경고 메일을 받지 못하므로 아래 자동 갱신을 꼭 등록합니다.

3. **반영:** server Actions 에서 **Backend CI/CD → Run workflow**(develop) 로 재배포합니다. 로그에 `==> nginx 설정: https.conf` 가 나오면 적용된 것입니다.

   ```bash
   curl -I https://api.umc-dopamine-a.p-e.kr/api/health
   ```

4. **자동 갱신 (EC2 cron, 최초 1번):** 만료 30일 이내일 때만 실제 갱신하고 nginx 를 다시 읽습니다.

   ```bash
   (crontab -l 2>/dev/null; echo '0 3 * * * bash $HOME/app/certbot-renew.sh >> $HOME/app/certbot-renew.log 2>&1') | crontab -
   ```

### 6.1. 프론트(다른 도메인)에서 호출할 때 backend 환경변수

프론트(Vercel)와 API 도메인이 달라 CORS 와 쿠키 설정이 필요합니다. backend 가 읽는 값으로, `APP_ENV` 시크릿에 줄을 추가해 넣습니다 (5.4 처럼 전체를 다시 등록, 값은 프론트 도메인이 정해진 뒤 결정).

```dotenv
CORS_ALLOWED_ORIGINS=https://<프론트 도메인>          # 여러 개면 쉼표로 구분
REFRESH_COOKIE_SAME_SITE=None                        # 다른 사이트에서 쿠키를 보내려면 None
REFRESH_COOKIE_SECURE=true                           # SameSite=None 이면 반드시 true (HTTPS 전용)
```

- 프론트와 API 가 서로 다른 사이트(예: `*.vercel.app` 과 `*.p-e.kr`)면 Safari 등 서드파티 쿠키를 막는 브라우저에서 리프레시 쿠키가 전달되지 않을 수 있습니다. 같은 사이트로 맞추려면 프론트도 같은 도메인 아래(예: `umc-dopamine-a.p-e.kr`)로 연결합니다.

## 7. 운영

```bash
cd ~/app
docker compose --env-file .deploy.env ps               # 컨테이너 상태
docker compose --env-file .deploy.env logs -f backend  # 백엔드 로그
docker compose --env-file .deploy.env logs -f proxy    # nginx 로그
cat .deploy.env                                        # 현재 배포 이미지 (커밋 SHA)
```

| 작업 | 방법 |
| --- | --- |
| 재배포 | server Actions → **Backend CI/CD → Run workflow** (develop) |
| 수동 롤백 | `.deploy.env` 의 `BACKEND_IMAGE` 를 이전 SHA 태그로 수정 → `docker compose --env-file .deploy.env up -d` |
| 환경변수 변경 | `.env` 수정(또는 `APP_ENV` 수정 후 재배포) → `docker compose --env-file .deploy.env up -d backend` |
| 비용 절감 | 사용하지 않는 기간에 EC2 중지, RDS 일시 중지 (RDS는 7일 후 자동 재시작) |

## 8. 재사용 워크플로 입력값

| 입력 | 기본값 | 설명 |
| --- | --- | --- |
| `deploy` | `true` | `false` 면 테스트·빌드만 |
| `image-name` | `dopamine-server` | `ghcr.io/<org 소문자>/<image-name>` |
| `java-version` | `21` | |
| `run-tests` | `true` | |
| `dockerfile` | `Dockerfile` | |
| `platform` | `linux/amd64` | Graviton(`t4g` 등) 인스턴스는 `linux/arm64` |
| `infra-ref` | `develop` | `deploy/` 를 가져올 infra ref |
| `deploy-dir` | `app` | EC2 배포 폴더 (홈 기준) |
| `health-path` | `/` | 5xx·연결 실패가 아니면 정상. actuator 도입 시 `/actuator/health` |

## 9. 문제 해결

| 증상 | 확인할 것 |
| --- | --- |
| `Resolve dependencies` 실패 (`Received status code 429`) | Maven Central 일시 거부. 워크플로가 30·60·90초 간격으로 최대 4번 재시도하며, 그래도 실패하면 잠시 후 **Re-run jobs** |
| `Run deploy.sh on EC2` 단계 SSH 실패 | `EC2_HOST`(탄력적 IP), `EC2_USER`, `EC2_SSH_KEY`(pem 전체), 보안그룹 22 허용 |
| `.env 가 없습니다` | 5.4 진행 (`~/app/.env` 또는 `APP_ENV`) |
| 헬스체크 실패 후 롤백 | Actions 로그의 backend 로그, `docker compose ... logs backend` (DB 접속 정보, 메모리) |
| backend 가 RDS에 접속 못함 | EC2와 RDS가 같은 보안그룹(`default`)인지, `SPRING_DATASOURCE_URL` 엔드포인트·스키마명 |
| 502 Bad Gateway | backend 기동 중이거나 종료됨: `docker compose ... ps`, `logs backend` |
| 이미지 push 실패 (`denied`, `permission_denied`) | server 호출 워크플로의 `permissions: packages: write`, 조직의 패키지 생성 허용 여부, 패키지 **Manage Actions access** 에 server 레포가 Write 로 있는지 |
| 이미지 pull 실패 | 패키지 **Manage Actions access** 에 server 레포 Read 권한, 이미지 경로가 소문자인지 |

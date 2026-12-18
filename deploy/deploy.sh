#!/usr/bin/env bash
# EC2 에서 실행: 새 이미지를 받아 교체하고, 헬스체크 실패 시 직전 이미지로 롤백한다.
#
# 필요한 환경변수
#   BACKEND_IMAGE        배포할 이미지 (예: ghcr.io/<org>/dopamine-server:<sha>)
#   HEALTH_PATH          헬스체크 경로 (기본 /)
#   REGISTRY_USERNAME    (선택) private 이미지 pull 용. 레지스트리는 BACKEND_IMAGE 의 호스트
#   REGISTRY_TOKEN       (선택) 단기 토큰이므로 pull 후 바로 로그아웃한다
set -euo pipefail

cd "$(dirname "$0")"

: "${BACKEND_IMAGE:?BACKEND_IMAGE is required}"
HEALTH_PATH="${HEALTH_PATH:-/}"
HEALTH_RETRIES="${HEALTH_RETRIES:-30}"
HEALTH_INTERVAL="${HEALTH_INTERVAL:-3}"
# HTTPS 도메인. 이 도메인의 인증서가 발급돼 있으면 nginx 를 https.conf 로 띄운다.
API_DOMAIN="${API_DOMAIN:-api.umc-dopamine-a.p-e.kr}"

COMPOSE=(docker compose --env-file .deploy.env)

if [[ ! -f .env ]]; then
    echo "::error::.env 가 없습니다. .env.example 을 참고해 $(pwd)/.env 를 만들거나 APP_ENV 시크릿을 등록하세요." >&2
    exit 1
fi

# certbot 볼륨 폴더를 배포 사용자 소유로 미리 만든다 (없으면 Docker 가 root 소유로 생성).
mkdir -p certbot/www certbot/conf

# 이미지 경로의 첫 부분이 호스트(점·콜론 포함)면 그 레지스트리, 아니면 Docker Hub.
REGISTRY=""
first="${BACKEND_IMAGE%%/*}"
if [[ "$BACKEND_IMAGE" == */* && "$first" == *[.:]* ]]; then
    REGISTRY="$first"
fi

registry_logout() {
    docker logout ${REGISTRY:+"$REGISTRY"} >/dev/null 2>&1 || true
}

if [[ -n "${REGISTRY_USERNAME:-}" && -n "${REGISTRY_TOKEN:-}" ]]; then
    echo "$REGISTRY_TOKEN" | docker login ${REGISTRY:+"$REGISTRY"} -u "$REGISTRY_USERNAME" --password-stdin >/dev/null
    # 단기 토큰을 EC2 에 남기지 않는다 (pull 실패로 중단돼도 로그아웃).
    trap registry_logout EXIT
fi

# 롤백용으로 현재 배포 정보를 보관한다.
if [[ -f .deploy.env ]]; then
    cp .deploy.env .deploy.env.prev
fi
# 인증서가 있으면 HTTPS 설정을 쓴다. live/ 는 root 전용(700)이라 읽을 수 있는 renewal/ 설정 파일로 판단한다.
if [[ -f "certbot/conf/renewal/${API_DOMAIN}.conf" ]]; then
    NGINX_CONF=https.conf
else
    NGINX_CONF=default.conf
fi
echo "==> nginx 설정: ${NGINX_CONF}"
{
    echo "BACKEND_IMAGE=${BACKEND_IMAGE}"
    echo "NGINX_CONF=${NGINX_CONF}"
} > .deploy.env

echo "==> pull ${BACKEND_IMAGE}"
"${COMPOSE[@]}" pull backend proxy

# pull 이 끝나면 바로 로그아웃한다. 롤백은 로컬에 남은 이전 이미지를 쓰므로 로그인이 필요 없다.
registry_logout

echo "==> up"
"${COMPOSE[@]}" up -d --remove-orphans

# actuator 가 없어도 동작하도록, 5xx/연결 실패가 아니면 정상으로 본다.
# HTTPS 일 때 80 은 리다이렉트(301)만 하므로, 443 에 도메인으로 접속해 인증서까지 함께 확인한다.
if [[ "$NGINX_CONF" == https.conf ]]; then
    HEALTH_CURL=(curl -s --resolve "${API_DOMAIN}:443:127.0.0.1" "https://${API_DOMAIN}${HEALTH_PATH}")
else
    HEALTH_CURL=(curl -s "http://localhost${HEALTH_PATH}")
fi

check_health() {
    local code
    for ((i = 1; i <= HEALTH_RETRIES; i++)); do
        code=$("${HEALTH_CURL[@]}" -o /dev/null -w '%{http_code}' || true)
        if [[ "$code" =~ ^[1-4][0-9][0-9]$ ]]; then
            echo "==> healthy (HTTP ${code}, ${i}/${HEALTH_RETRIES})"
            return 0
        fi
        echo "    waiting... (HTTP ${code:-000}, ${i}/${HEALTH_RETRIES})"
        sleep "$HEALTH_INTERVAL"
    done
    return 1
}

# 배포에 성공했을 때만 호출: 같은 저장소(BACKEND_IMAGE 의 태그를 뺀 부분)의 backend 이미지 중
# 지금 배포한 이미지와 컨테이너가 쓰는 이미지를 빼고 모두 지운다. nginx 등 다른 저장소는 건드리지 않는다.
# 다음 배포가 실패하면 그때 실행 중인 이 이미지로 롤백하므로, 구버전은 남길 필요가 없다.
prune_old_backend_images() {
    local repo="$BACKEND_IMAGE" last="${BACKEND_IMAGE##*/}"
    repo="${repo%@*}"
    if [[ "$last" == *:* ]]; then
        repo="${repo%:*}"
    fi

    local keep=() id
    id=$(docker image inspect --format '{{.Id}}' "$BACKEND_IMAGE" 2>/dev/null || true)
    [[ -n "$id" ]] && keep+=("$id")
    local cid
    while read -r cid; do
        [[ -z "$cid" ]] && continue
        id=$(docker inspect --format '{{.Image}}' "$cid" 2>/dev/null || true)
        [[ -n "$id" ]] && keep+=("$id")
    done < <(docker ps -aq 2>/dev/null || true)

    local removed=() ref short tag
    while read -r id ref tag; do
        [[ -z "$id" ]] && continue
        if printf '%s\n' "${keep[@]}" | grep -q "${id#sha256:}"; then
            continue
        fi
        # 태그가 없으면(<none>) ID 로, 있으면 태그로 지운다 (같은 ID 의 다른 태그가 남아 있을 수 있음).
        if [[ "$tag" == "<none>" ]]; then short="$id"; else short="${ref}:${tag}"; fi
        if docker image rm "$short" >/dev/null 2>&1; then
            removed+=("$short")
        else
            echo "    (삭제 건너뜀: ${short})"
        fi
    done < <(docker image ls "$repo" --no-trunc --format '{{.ID}} {{.Repository}} {{.Tag}}' 2>/dev/null || true)

    echo "==> 구버전 backend 이미지 ${#removed[@]}개 삭제"
    if ((${#removed[@]})); then
        printf '    - %s\n' "${removed[@]}"
    fi
    # 태그 없는 dangling 이미지(다른 저장소 포함)는 기존처럼 정리한다.
    docker image prune -f >/dev/null 2>&1 || true
}

if check_health; then
    prune_old_backend_images || echo "::warning::구버전 이미지 정리에 실패했습니다 (배포는 성공)."
    echo "==> deployed ${BACKEND_IMAGE}"
    exit 0
fi

echo "::error::헬스체크 실패. backend 로그:" >&2
docker logs --tail 100 backend >&2 || true

if [[ -f .deploy.env.prev ]]; then
    echo "==> 직전 이미지로 롤백" >&2
    mv .deploy.env.prev .deploy.env
    "${COMPOSE[@]}" up -d --remove-orphans
fi
exit 1

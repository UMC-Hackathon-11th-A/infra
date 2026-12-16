#!/usr/bin/env bash
# EC2 에서 실행: 새 이미지를 받아 교체하고, 헬스체크 실패 시 직전 이미지로 롤백한다.
#
# 필요한 환경변수
#   BACKEND_IMAGE        배포할 이미지 (예: user/dopamine-server:<sha>)
#   HEALTH_PATH          헬스체크 경로 (기본 /)
#   REGISTRY_USERNAME    (선택) private 이미지 pull 용
#   REGISTRY_TOKEN       (선택)
set -euo pipefail

cd "$(dirname "$0")"

: "${BACKEND_IMAGE:?BACKEND_IMAGE is required}"
HEALTH_PATH="${HEALTH_PATH:-/}"
HEALTH_RETRIES="${HEALTH_RETRIES:-30}"
HEALTH_INTERVAL="${HEALTH_INTERVAL:-3}"

COMPOSE=(docker compose --env-file .deploy.env)

if [[ ! -f .env ]]; then
    echo "::error::.env 가 없습니다. .env.example 을 참고해 $(pwd)/.env 를 만들거나 APP_ENV 시크릿을 등록하세요." >&2
    exit 1
fi

# certbot 볼륨 폴더를 배포 사용자 소유로 미리 만든다 (없으면 Docker 가 root 소유로 생성).
mkdir -p certbot/www certbot/conf

if [[ -n "${REGISTRY_USERNAME:-}" && -n "${REGISTRY_TOKEN:-}" ]]; then
    echo "$REGISTRY_TOKEN" | docker login -u "$REGISTRY_USERNAME" --password-stdin >/dev/null
fi

# 롤백용으로 현재 배포 정보를 보관한다.
if [[ -f .deploy.env ]]; then
    cp .deploy.env .deploy.env.prev
fi
echo "BACKEND_IMAGE=${BACKEND_IMAGE}" > .deploy.env

echo "==> pull ${BACKEND_IMAGE}"
"${COMPOSE[@]}" pull backend proxy

echo "==> up"
"${COMPOSE[@]}" up -d --remove-orphans

# actuator 가 없어도 동작하도록, 5xx/연결 실패가 아니면 정상으로 본다.
check_health() {
    local code
    for ((i = 1; i <= HEALTH_RETRIES; i++)); do
        code=$(curl -s -o /dev/null -w '%{http_code}' "http://localhost${HEALTH_PATH}" || true)
        if [[ "$code" =~ ^[1-4][0-9][0-9]$ ]]; then
            echo "==> healthy (HTTP ${code}, ${i}/${HEALTH_RETRIES})"
            return 0
        fi
        echo "    waiting... (HTTP ${code:-000}, ${i}/${HEALTH_RETRIES})"
        sleep "$HEALTH_INTERVAL"
    done
    return 1
}

if check_health; then
    docker image prune -f >/dev/null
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

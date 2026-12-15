#!/usr/bin/env bash
# EC2 최초 1회 실행: Docker/Compose 설치, 스왑 추가, 배포 폴더 생성.
# 지원: Ubuntu 22.04/24.04, Amazon Linux 2023
#   사용법: sudo bash ec2-setup.sh [배포유저(기본: SUDO_USER)] [배포폴더(기본: ~/app)]
set -euo pipefail

DEPLOY_USER="${1:-${SUDO_USER:-ubuntu}}"
DEPLOY_HOME=$(getent passwd "$DEPLOY_USER" | cut -d: -f6)
DEPLOY_DIR="${2:-${DEPLOY_HOME}/app}"
SWAP_SIZE="${SWAP_SIZE:-2G}"

if [[ $EUID -ne 0 ]]; then
    echo "sudo 로 실행하세요." >&2
    exit 1
fi

# shellcheck source=/dev/null
. /etc/os-release
echo "==> OS: ${PRETTY_NAME}, user: ${DEPLOY_USER}, dir: ${DEPLOY_DIR}"

if ! command -v docker >/dev/null; then
    case "$ID" in
        ubuntu|debian)
            apt-get update -y
            apt-get install -y ca-certificates curl
            install -m 0755 -d /etc/apt/keyrings
            curl -fsSL "https://download.docker.com/linux/${ID}/gpg" -o /etc/apt/keyrings/docker.asc
            chmod a+r /etc/apt/keyrings/docker.asc
            echo "deb [arch=$(dpkg --print-architecture) signed-by=/etc/apt/keyrings/docker.asc] https://download.docker.com/linux/${ID} ${VERSION_CODENAME} stable" \
                > /etc/apt/sources.list.d/docker.list
            apt-get update -y
            apt-get install -y docker-ce docker-ce-cli containerd.io docker-buildx-plugin docker-compose-plugin
            ;;
        amzn)
            dnf install -y docker
            mkdir -p /usr/local/lib/docker/cli-plugins
            curl -fsSL "https://github.com/docker/compose/releases/latest/download/docker-compose-linux-$(uname -m)" \
                -o /usr/local/lib/docker/cli-plugins/docker-compose
            chmod +x /usr/local/lib/docker/cli-plugins/docker-compose
            ;;
        *)
            echo "지원하지 않는 OS: $ID" >&2
            exit 1
            ;;
    esac
fi

systemctl enable --now docker
usermod -aG docker "$DEPLOY_USER"

# 1GB 인스턴스에서 JVM OOM 방지용 스왑
if ! swapon --show | grep -q /swapfile; then
    echo "==> swap ${SWAP_SIZE} 생성"
    fallocate -l "$SWAP_SIZE" /swapfile
    chmod 600 /swapfile
    mkswap /swapfile
    swapon /swapfile
    grep -q '/swapfile' /etc/fstab || echo '/swapfile none swap sw 0 0' >> /etc/fstab
fi

mkdir -p "$DEPLOY_DIR"
chown -R "$DEPLOY_USER:$DEPLOY_USER" "$DEPLOY_DIR"

docker --version
docker compose version
echo "==> 완료. 재접속 후 docker 명령을 sudo 없이 사용할 수 있습니다."
echo "    다음 단계: ${DEPLOY_DIR}/.env 작성 (infra/deploy/.env.example 참고)"

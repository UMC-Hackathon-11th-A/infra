#!/usr/bin/env bash
# EC2 에서 cron 으로 실행: 만료 30일 이내인 인증서를 갱신하고 proxy 설정을 다시 읽는다.
#   0 3 * * * bash $HOME/app/certbot-renew.sh >> $HOME/app/certbot-renew.log 2>&1
set -euo pipefail

cd "$(dirname "$0")"

COMPOSE=(docker compose --env-file .deploy.env)

"${COMPOSE[@]}" --profile certbot run --rm certbot renew \
    --webroot -w /var/www/certbot --quiet
"${COMPOSE[@]}" exec -T proxy nginx -s reload

echo "$(date '+%F %T') renew check done"

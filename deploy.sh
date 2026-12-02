#!/usr/bin/env bash
# Build image ở máy local → đẩy lên EC2 qua ssh → docker compose up.
# Dùng: ./deploy.sh                 (IP lấy từ .server-ip do provision.sh ghi)
#       DOMAIN=backlog.example.com ./deploy.sh    (domain riêng đã trỏ A record về IP)
#       SKIP_BUILD=1 ./deploy.sh      (chỉ đẩy lại config/.env, không build)
#       ONLY=api ./deploy.sh          (chỉ build + đẩy 1 image: api | fe)
#       PUSH_ENV=1 ./deploy.sh        (ghi đè .env trên server bằng .env.prod — bình thường
#                                      .env do CI ghi từ secret SERVER_ENV, script này không đụng)
# Luôn đẩy kèm ci-deploy.sh và cài key CI (~/.ssh/backlog-ci.pub) vào authorized_keys với
# command= khoá, nên ci-deploy.sh trên server không bao giờ lệch bản local.
# Cũng đẩy backup-db.sh và cài cron backup DB mỗi đêm, watchdog.sh (cron mỗi phút restart api treo),
# cài CloudWatch Agent đẩy error.log của API.
set -euo pipefail
cd "$(dirname "$0")"

IP="${IP:-$(cat .server-ip 2>/dev/null || true)}"
[ -n "$IP" ] || { echo "Chưa có IP: chạy ./provision.sh hoặc IP=<ip> ./deploy.sh"; exit 1; }
echo "$IP" > .server-ip
DOMAIN="${DOMAIN:-$(grep -E '^DOMAIN=' .env.prod 2>/dev/null | cut -d= -f2- || true)}"
DOMAIN="${DOMAIN:-${IP//./-}.sslip.io}"
KEY_FILE="${KEY_FILE:-$HOME/.ssh/backlog-aws}"
SSH=(ssh -i "$KEY_FILE" -o StrictHostKeyChecking=accept-new "ubuntu@$IP")
ONLY="${ONLY:-}"

echo "==> Đợi server cài xong docker"
until "${SSH[@]}" 'test -f /var/lib/cloud/backlog-ready && docker info >/dev/null 2>&1'; do sleep 10; done

./make-env.sh "$DOMAIN"

IMAGES=()
if [ -z "${SKIP_BUILD:-}" ]; then
  if [ -z "$ONLY" ] || [ "$ONLY" = api ]; then
    echo "==> Build backlog-api"
    docker build --platform linux/amd64 -t backlog-api:latest ../BE
    IMAGES+=(backlog-api:latest)
  fi
  if [ -z "$ONLY" ] || [ "$ONLY" = fe ]; then
    echo "==> Build backlog-fe"
    # Dockerfile nằm trong repo FE (dùng chung với CI); nhánh cũ chưa có thì dùng bản ở đây
    FE_DOCKERFILE=../FE/Dockerfile; [ -f "$FE_DOCKERFILE" ] || FE_DOCKERFILE=fe.Dockerfile
    GOOGLE_CLIENT_ID="$(grep -E '^GOOGLE_CLIENT_ID=' .env.prod | cut -d= -f2- || true)"
    docker build --platform linux/amd64 -f "$FE_DOCKERFILE" \
      --build-arg NEXT_PUBLIC_GOOGLE_CLIENT_ID="$GOOGLE_CLIENT_ID" \
      -t backlog-fe:latest ../FE
    IMAGES+=(backlog-fe:latest)
  fi
  echo "==> Đẩy image lên server: ${IMAGES[*]}"
  docker save "${IMAGES[@]}" | gzip -1 | "${SSH[@]}" 'gunzip | docker load'
fi

echo "==> Đẩy cấu hình"
scp -i "$KEY_FILE" -q docker-compose.prod.yml "ubuntu@$IP:backlog/docker-compose.yml"
scp -i "$KEY_FILE" -q Caddyfile "ubuntu@$IP:backlog/Caddyfile"
scp -i "$KEY_FILE" -q ci-deploy.sh "ubuntu@$IP:backlog/ci-deploy.sh"
scp -i "$KEY_FILE" -q backup-db.sh "ubuntu@$IP:backlog/backup-db.sh"
scp -i "$KEY_FILE" -q watchdog.sh "ubuntu@$IP:backlog/watchdog.sh"
scp -i "$KEY_FILE" -q rds-check.sh "ubuntu@$IP:backlog/rds-check.sh"
"${SSH[@]}" 'chmod +x backlog/ci-deploy.sh backlog/backup-db.sh backlog/watchdog.sh backlog/rds-check.sh'
# CA của RDS (api + backup kết nối DB bằng TLS có kiểm chứng chỉ)
"${SSH[@]}" 'test -s backlog/rds-ca.pem || curl -fsSLo backlog/rds-ca.pem https://truststore.pki.rds.amazonaws.com/ap-southeast-2/ap-southeast-2-bundle.pem'

# Watchdog API mỗi phút (root: cần docker + ghi error.log trong volume). Idempotent.
"${SSH[@]}" "printf '%s\n' 'SHELL=/bin/bash' 'PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin' \
  '* * * * * root /home/ubuntu/backlog/watchdog.sh' | sudo tee /etc/cron.d/taskboardly-watchdog >/dev/null"

# Backup DB mỗi đêm 02:00 giờ VN (server chạy UTC). Idempotent.
CRON_LINE='0 19 * * * /home/ubuntu/backlog/backup-db.sh >> /home/ubuntu/backlog/backups/backup.log 2>&1'
"${SSH[@]}" "mkdir -p -m 700 backlog/backups && { crontab -l 2>/dev/null | grep -vF backup-db.sh; echo '$CRON_LINE'; } | crontab -"

# .env: nguồn chuẩn là secret SERVER_ENV (CI ghi qua `ci-deploy.sh env`). Chỉ ghi đè khi
# PUSH_ENV=1 hoặc server chưa có .env (lần đầu — `env` của CI cần .env sẵn để so POSTGRES_*).
if [ -n "${PUSH_ENV:-}" ] || ! "${SSH[@]}" 'test -f backlog/.env'; then
  echo "==> Đẩy .env (từ .env.prod)"
  scp -i "$KEY_FILE" -q .env.prod "ubuntu@$IP:backlog/.env"
  "${SSH[@]}" 'chmod 600 backlog/.env'
else
  echo "==> Giữ .env trên server (CI quản lý qua SERVER_ENV; PUSH_ENV=1 để ghi đè)"
fi

# Key CI (GitHub Actions) chỉ chạy được ci-deploy.sh, không mở shell. Idempotent.
CI_PUB="${CI_PUB:-$HOME/.ssh/backlog-ci.pub}"
if [ -f "$CI_PUB" ]; then
  CI_LINE="command=\"/home/ubuntu/backlog/ci-deploy.sh\",no-port-forwarding,no-X11-forwarding,no-agent-forwarding,no-pty $(cut -d' ' -f1,2 "$CI_PUB") backlog-ci"
  "${SSH[@]}" "grep -qF '$(cut -d' ' -f2 "$CI_PUB")' ~/.ssh/authorized_keys 2>/dev/null \
    || { printf '%s\n' '$CI_LINE' >> ~/.ssh/authorized_keys && echo '+ key CI đã thêm vào authorized_keys'; }"
else
  echo "(!) Không có $CI_PUB — bỏ qua cài key CI. Tạo: ssh-keygen -t ed25519 -N '' -C backlog-ci -f ~/.ssh/backlog-ci"
fi

echo "==> Khởi động"
"${SSH[@]}" 'cd backlog && docker compose up -d --remove-orphans && docker image prune -f >/dev/null && docker compose ps'

# CloudWatch Agent: error.log của API → log group /taskboardly/api/error. Idempotent, lỗi không chặn deploy.
# Cần role EC2 có CloudWatchAgentServerPolicy; metric filter, alarm, SNS tạo trên Console (README).
echo "==> CloudWatch Agent"
scp -i "$KEY_FILE" -q cloudwatch-agent.json "ubuntu@$IP:/tmp/amazon-cloudwatch-agent.json"
"${SSH[@]}" 'set -e; CWA=/opt/aws/amazon-cloudwatch-agent
  if [ ! -x $CWA/bin/amazon-cloudwatch-agent-ctl ]; then
    curl -fsSLo /tmp/cwa.deb https://amazoncloudwatch-agent-ap-southeast-2.s3.ap-southeast-2.amazonaws.com/ubuntu/amd64/latest/amazon-cloudwatch-agent.deb
    sudo dpkg -i /tmp/cwa.deb >/dev/null && rm -f /tmp/cwa.deb
  fi
  sudo $CWA/bin/amazon-cloudwatch-agent-ctl -a fetch-config -m ec2 -s -c file:/tmp/amazon-cloudwatch-agent.json >/dev/null
  sudo $CWA/bin/amazon-cloudwatch-agent-ctl -a status | grep -q "\"status\": \"running\""' \
  || echo "(!) CloudWatch Agent lỗi — xem /opt/aws/amazon-cloudwatch-agent/logs/amazon-cloudwatch-agent.log"

echo
echo "Xong: https://$DOMAIN"
echo "Log API: ssh -i $KEY_FILE ubuntu@$IP 'cd backlog && docker compose logs -f api'"

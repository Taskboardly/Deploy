#!/usr/bin/env bash
# Sinh deploy/.env.prod cho server. Chạy lại không đổi secret cũ (JWT, mật khẩu DB):
# chỉ tạo mới khi file chưa có. Key bên thứ ba (Brevo, AI, Google) copy từ BE/.env.
# Dùng: ./make-env.sh <domain>     vd: ./make-env.sh 13-212-10-20.sslip.io
set -euo pipefail
cd "$(dirname "$0")"

DOMAIN="${1:?Cần domain, vd 13-212-10-20.sslip.io}"
OUT=.env.prod
SRC=../BE/.env

from_src() { [ -f "$SRC" ] && grep -E "^$1=" "$SRC" | tail -1 | cut -d= -f2- || true; }
from_out() { [ -f "$OUT" ] && grep -E "^$1=" "$OUT" | tail -1 | cut -d= -f2- || true; }
keep_or_gen() { local v; v="$(from_out "$1")"; [ -n "$v" ] && echo "$v" || openssl rand -hex "${2:-32}"; }

PG_PASSWORD="$(keep_or_gen POSTGRES_PASSWORD 24)"
JWT_ACCESS="$(keep_or_gen JWT_ACCESS_SECRET)"
JWT_REFRESH="$(keep_or_gen JWT_REFRESH_SECRET)"
URL="https://$DOMAIN"

umask 077
cat > "$OUT" <<EOF
DOMAIN=$DOMAIN
NODE_ENV=production
APP_NAME=backlog
API_PREFIX=api/v1
FRONTEND_URL=$URL
WEBSITE_DOMAIN=$URL
CORS_ORIGINS=$URL
APP_PUBLIC_URL=$URL
LOG_DIR=logs

STORAGE_DRIVER=s3
S3_REGION=ap-southeast-2
S3_BUCKET=taskboardly-uploads
S3_KEY_PREFIX=attachments
UPLOAD_DIR=uploads
UPLOAD_BASE_URL=$URL/uploads

DB_HOST=$(from_out DB_HOST)
POSTGRES_USER=backlog
POSTGRES_PASSWORD=$PG_PASSWORD
POSTGRES_DB=backlog
POSTGRES_SCHEMA=public

JWT_ACCESS_SECRET=$JWT_ACCESS
JWT_REFRESH_SECRET=$JWT_REFRESH
JWT_ACCESS_EXPIRES_IN=15m
JWT_REFRESH_EXPIRES_IN=7d

BREVO_API_KEY=$(from_src BREVO_API_KEY)
MAIL_SENDER_EMAIL=$(from_src MAIL_SENDER_EMAIL)
MAIL_SENDER_NAME=$(from_src MAIL_SENDER_NAME)
GOOGLE_CLIENT_ID=$(from_src GOOGLE_CLIENT_ID)

# AI_PROVIDER: claude | gemini | openai-compatible — lấy theo BE/.env (trống → claude).
AI_PROVIDER=$(from_src AI_PROVIDER)
ANTHROPIC_API_KEY=$(from_src ANTHROPIC_API_KEY)
ANTHROPIC_WORKSPACE_ID=$(from_src ANTHROPIC_WORKSPACE_ID)
# Key + endpoint cho gemini / openai-compatible (gemini để trống AI_BASE_URL).
AI_API_KEY=$(from_src AI_API_KEY)
AI_BASE_URL=$(from_src AI_BASE_URL)
# Trống → model mặc định theo provider (claude-opus-5-5 / gemini-2.5-flash).
AI_MODEL=$(from_src AI_MODEL)
AI_MODEL_LIGHT=$(from_src AI_MODEL_LIGHT)
AI_MAX_OUTPUT_TOKENS=$(from_src AI_MAX_OUTPUT_TOKENS)
# Trần chi phí theo tài khoản: lượt /ai/chat mỗi user mỗi ngày (UTC), 0 = tắt.
AI_DAILY_REQUEST_LIMIT=200

SOCKET_PATH=/socket.io
SOCKET_REDIS_ADAPTER_ENABLED=false
NOTIFICATION_EMAIL_ENABLED=true
NOTIFICATION_WORKER_ENABLED=true
NOTIFICATION_CRON_TIMEZONE=Asia/Ho_Chi_Minh
EOF
# Bỏ các dòng rỗng giá trị để app dùng default thay vì chuỗi rỗng
sed -i -E '/^[A-Z_]+=$/d' "$OUT"
echo "Đã ghi deploy/$OUT cho $URL"

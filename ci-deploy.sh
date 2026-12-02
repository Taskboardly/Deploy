#!/bin/bash
# Forced command cho key SSH của GitHub Actions (xem authorized_keys trên server):
# key CI chỉ chạy được script này, không mở được shell.
#   load <api|fe>             stdin = `docker save | gzip`
#   up <api|fe> <git-sha>     chạy image vừa load, giữ bản cũ làm :previous
#   env api                   stdin = nội dung .env (GitHub secret SERVER_ENV); giữ bản cũ làm .env.previous
#   rollback <api|fe>         quay về :previous (api: kèm .env.previous)
set -euo pipefail
cd /home/ubuntu/backlog

read -r action service tag _ <<<"${SSH_ORIGINAL_COMMAND:-}"
case "${service:-}" in api|fe) ;; *) echo "service phải là api|fe" >&2; exit 2 ;; esac
image="backlog-$service"

case "${action:-}" in
  load)
    gunzip | docker load
    ;;
  up)
    [[ "${tag:-}" =~ ^[0-9a-f]{7,40}$ ]] || { echo "tag không hợp lệ" >&2; exit 2; }
    docker image inspect "$image:$tag" >/dev/null
    # Migration chạy lúc api khởi động và rollback không trả lại schema → dump DB trước
    [ "$service" = api ] && ./backup-db.sh predeploy
    current=$(docker inspect --format '{{.Image}}' "backlog-$service-1" 2>/dev/null || true)
    [ -n "$current" ] && docker tag "$current" "$image:previous"
    docker tag "$image:$tag" "$image:latest"
    docker compose up -d --no-deps "$service"
    # Chỉ giữ latest, previous và bản vừa deploy
    docker images "$image" --format '{{.Tag}}' \
      | grep -vxE "latest|previous|$tag" \
      | xargs -r -I{} docker rmi "$image:{}" >/dev/null || true
    docker image prune -f >/dev/null
    ;;
  env)
    [ "$service" = api ] || { echo "env chỉ dành cho api" >&2; exit 2; }
    new=$(mktemp .env.new.XXXXXX)
    trap 'rm -f "$new"' EXIT
    head -c 65536 | tr -d '\r' >"$new"
    bad=$(grep -nvE '^([A-Z_][A-Z0-9_]*=.*|#.*|)$' "$new" | cut -d: -f1 | tr '\n' ' ' || true)
    [ -z "$bad" ] || { echo "SERVER_ENV sai định dạng KEY=VALUE ở dòng: $bad" >&2; exit 2; }
    for key in DOMAIN DB_HOST POSTGRES_USER POSTGRES_PASSWORD POSTGRES_DB JWT_ACCESS_SECRET JWT_REFRESH_SECRET; do
      grep -qE "^$key=." "$new" || { echo "SERVER_ENV thiếu $key" >&2; exit 2; }
    done
    # Mật khẩu/DB phải đổi trong chính DB (RDS: ALTER ROLE) — đổi ở đây là api mất kết nối DB
    for key in DB_HOST POSTGRES_USER POSTGRES_PASSWORD POSTGRES_DB; do
      [ "$(grep -E "^$key=" .env | cut -d= -f2-)" = "$(grep -E "^$key=" "$new" | cut -d= -f2-)" ] \
        || { echo "Không đổi $key qua CI (sửa .env trên server + trong DB trước, rồi mới cập nhật SERVER_ENV)" >&2; exit 2; }
    done
    # Đổi driver phải chuyển file giữa 2 nơi — SERVER_ENV cũ không được âm thầm kéo production về driver khác
    [ "$(grep -E '^STORAGE_DRIVER=' .env | cut -d= -f2-)" = "$(grep -E '^STORAGE_DRIVER=' "$new" | cut -d= -f2-)" ] \
      || { echo "SERVER_ENV lệch STORAGE_DRIVER với server — cập nhật secret cho khớp .env trên server" >&2; exit 2; }
    # Luôn chụp .env hiện tại để rollback api quay về đúng cấu hình của lần deploy trước
    cp -p .env .env.previous
    if cmp -s <(grep -v '^$' "$new") <(grep -v '^$' .env); then
      echo ".env không đổi"
    else
      chmod 600 "$new"
      mv "$new" .env
      echo ".env đã cập nhật"
    fi
    ;;
  rollback)
    docker image inspect "$image:previous" >/dev/null
    docker tag "$image:previous" "$image:latest"
    if [ "$service" = api ] && [ -f .env.previous ]; then cp -p .env.previous .env; fi
    docker compose up -d --no-deps "$service"
    ;;
  *)
    echo "action phải là load|up|env|rollback" >&2
    exit 2
    ;;
esac

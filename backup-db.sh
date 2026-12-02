#!/bin/bash
# Dump Postgres ra ~/backlog/backups rồi đẩy lên s3://$S3_BUCKET/backups/db/ (IAM role của EC2).
# deploy.sh đẩy script này lên server và cài cron chạy mỗi đêm; ci-deploy.sh gọi trước khi chạy
# image api mới (migration chạy lúc api khởi động — rollback image không trả lại schema).
#   backup-db.sh              bản hằng đêm: dump + đẩy S3, giữ 3 bản local
#   backup-db.sh predeploy    chỉ dump local (deploy không phụ thuộc S3), giữ 5 bản
# Khôi phục: xem README.md mục "Backup database".
set -euo pipefail
cd "$(dirname "$0")"
umask 077

label="${1:-daily}"
case "$label" in
  daily) keep=3 ;;
  predeploy) keep=5 ;;
  *) echo "nhãn phải là daily|predeploy" >&2; exit 2 ;;
esac
env_val() { grep -E "^$1=" .env | tail -1 | cut -d= -f2-; }
user=$(env_val POSTGRES_USER)
db=$(env_val POSTGRES_DB)
host=$(env_val DB_HOST)

mkdir -p backups
name="backlog-$(date -u +%Y%m%dT%H%M%SZ)-$label.dump"
tmp="backups/.$name.tmp"
trap 'rm -f "$tmp"' EXIT

if [ -n "$host" ]; then
  # RDS: client pg 16 trong container, TLS kiểm chứng chỉ; mật khẩu qua biến môi trường, không lên dòng lệnh
  export PGPASSWORD; PGPASSWORD=$(env_val POSTGRES_PASSWORD)
  docker run --rm -e PGPASSWORD -v "$PWD/rds-ca.pem:/rds-ca.pem:ro" postgres:16-alpine \
    pg_dump -Fc "host=$host dbname=$db user=$user sslmode=verify-full sslrootcert=/rds-ca.pem" >"$tmp"
  check=(docker run --rm -i postgres:16-alpine pg_restore -f /dev/null)
else
  # Postgres cũ trong compose (trước khi chuyển RDS / sau khi quay lại)
  docker compose exec -T postgres pg_dump -U "$user" -Fc "$db" >"$tmp"
  check=(docker compose exec -T postgres pg_restore -f /dev/null)
fi
# Đọc lại toàn bộ dump: bản cụt (hết đĩa, DB chết giữa chừng) fail ở đây thay vì lúc cần khôi phục
"${check[@]}" <"$tmp"
mv "$tmp" "backups/$name"
echo "$(date -u +%FT%TZ) dump backups/$name ($(du -h "backups/$name" | cut -f1))"

if [ "$label" = daily ]; then
  bucket=$(env_val S3_BUCKET)
  region=$(env_val S3_REGION)
  docker run --rm -v "$PWD/backups:/backups:ro" public.ecr.aws/aws-cli/aws-cli \
    s3 cp "/backups/$name" "s3://$bucket/backups/db/$name" --region "$region" --only-show-errors
  echo "$(date -u +%FT%TZ) đã đẩy s3://$bucket/backups/db/$name"
fi

ls -1t backups/*-"$label".dump | tail -n +$((keep + 1)) | xargs -r rm -f

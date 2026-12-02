#!/bin/bash
# Thử kết nối RDS bằng chính image api trước khi cutover: Prisma (migrate lúc khởi động) + pg (runtime).
# Dùng: ./rds-check.sh [db]   (mặc định backlog_test). Mật khẩu user backlog đọc từ .rds-backlog-password.
set -euo pipefail
cd "$(dirname "$0")"
DB="${1:-backlog_test}"
HOST="${RDS_HOST:-taskboardly-drill.cbg8auem8cm7.ap-southeast-2.rds.amazonaws.com}"
RUN=(docker run --rm -e DB="$DB" -e HOST="$HOST"
  -v "$PWD/rds-ca.pem:/certs/rds-ca.pem:ro" -v "$PWD/.rds-backlog-password:/pw:ro" backlog-api:latest)
# Biến trong URL được mở rộng trong container (mật khẩu không đi qua dòng lệnh của host)
url='postgresql://backlog:$(cat /pw)@$HOST:5432/$DB?schema=public&sslmode=require&sslrootcert=/certs/rds-ca.pem&sslaccept=accept_invalid_certs'
Q='select (select count(*) from users) users,(select count(*) from boards) boards,(select count(*) from cards) cards'

echo "== 1. Prisma migrate status ($DB)"
"${RUN[@]}" sh -c "DATABASE_URL=\"$url\" npx prisma migrate status"

echo "== 2. pg như lúc api chạy ($DB)"
"${RUN[@]}" sh -c "DATABASE_URL=\"$url\" node -e 'const {Pool}=require(\"pg\");new Pool({connectionString:process.env.DATABASE_URL}).query(\"$Q\").then(r=>{console.log(\"pg OK (TLS + kiểm chứng chỉ):\",JSON.stringify(r.rows[0]));process.exit(0)},e=>{console.error(\"pg FAIL:\",e.message);process.exit(1)})'"

echo "== 3. DB hiện tại trên EC2 (để so)"
docker compose exec -T postgres psql -U backlog -d backlog -c "$Q"

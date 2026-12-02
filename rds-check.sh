#!/bin/bash
# Thử kết nối RDS bằng chính image api: Prisma (migrate lúc khởi động) + pg (runtime), so với số bản ghi.
# Dùng: ./rds-check.sh [db]   (mặc định backlog). Host + mật khẩu lấy từ .env (DB_HOST, POSTGRES_PASSWORD).
set -euo pipefail
cd "$(dirname "$0")"
DB="${1:-backlog}"
RUN=(docker run --rm --env-file .env -e DB="$DB" -v "$PWD/rds-ca.pem:/certs/rds-ca.pem:ro" backlog-api:latest)
# Biến trong URL được mở rộng trong container (mật khẩu không lên dòng lệnh của host)
url='postgresql://$POSTGRES_USER:$POSTGRES_PASSWORD@$DB_HOST:5432/$DB?schema=public&sslmode=require&sslrootcert=/certs/rds-ca.pem&sslaccept=accept_invalid_certs'
Q='select (select count(*) from users) users,(select count(*) from boards) boards,(select count(*) from cards) cards'

echo "== 1. Prisma migrate status ($DB)"
"${RUN[@]}" sh -c "DATABASE_URL=\"$url\" npx prisma migrate status"

echo "== 2. pg như lúc api chạy ($DB)"
"${RUN[@]}" sh -c "DATABASE_URL=\"$url\" node -e 'const {Pool}=require(\"pg\");new Pool({connectionString:process.env.DATABASE_URL}).query(\"$Q\").then(r=>{console.log(\"pg OK (TLS + kiểm chứng chỉ):\",JSON.stringify(r.rows[0]));process.exit(0)},e=>{console.error(\"pg FAIL:\",e.message);process.exit(1)})'"

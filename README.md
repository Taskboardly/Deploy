# Deploy Taskboardly lên AWS (EC2 + Docker Compose)

```
Internet ──443──▶ Caddy (HTTPS tự động)
                   ├─ /api/* /uploads/* /socket.io/* ─▶ api  (NestJS, migrate khi khởi động)
                   └─ còn lại ─────────────────────────▶ fe   (Next.js)
                  api ─▶ redis 7 (mạng docker) · RDS PostgreSQL 16 (private subnet, TLS, chỉ SG của EC2 vào được)
```

Một EC2 `t3.micro` (1 GB RAM + 2 GB swap), Ubuntu 24.04, region Sydney `ap-southeast-2` (free plan khoá project ở Sydney, đổi region phải nâng gói).
FE và BE chung một origin nên cookie đăng nhập và websocket chạy không cần CORS.
Domain mặc định là `<ip-gạch-ngang>.sslip.io` (miễn phí, có HTTPS) — đổi bằng `DOMAIN=...`.

## Chi phí ước tính (trừ vào credit $100)

| Khoản | /tháng |
|---|---|
| EC2 t3.micro (Sydney) | ~$9.6 |
| EBS gp3 20 GB | ~$1.9 |
| Public IPv4 (Elastic IP) | ~$3.6 |
| **Tổng** | **~$15** → đủ ~6 tháng |

`t3.small` (2 GB) mượt hơn nhưng ~$25/tháng (~4 tháng). Đổi: Stop instance → Actions → Instance settings → Change instance type → Start.

## Lần đầu — tạo EC2 trên Console

1. Đảm bảo đang ở region **Asia Pacific (Sydney) ap-southeast-2** (URL có `region=ap-southeast-2`).
2. **EC2 → Key pairs → Actions → Import key pair**: tên `backlog`, dán nội dung `~/.ssh/backlog-aws.pub`.
3. **EC2 → Launch instance**:
   - Name: `backlog`
   - AMI: **Ubuntu Server 24.04 LTS**, kiến trúc **64-bit (x86)**
   - Instance type: **t3.micro**
   - Key pair: `backlog`
   - Network settings → Create security group: ☑ SSH *từ My IP*, ☑ HTTPS, ☑ HTTP từ Internet
   - Storage: **20 GiB gp3**
   - Advanced details → **User data**: dán toàn bộ `server-init.sh`
   - Launch instance
4. **EC2 → Elastic IPs → Allocate Elastic IP address** → chọn IP vừa tạo → **Associate** với instance `backlog`.
5. Ở nhà cung cấp domain: tạo **A record** trỏ domain về Elastic IP.
6. Đợi DNS cập nhật (`dig +short <domain>` ra đúng IP), rồi:

```bash
cd deploy
IP=<elastic-ip> DOMAIN=<domain> ./deploy.sh   # build local, đẩy lên, chạy compose (~10 phút)
```

Hoặc tự động hoàn toàn bằng AWS CLI: `./provision.sh && ./deploy.sh`.

## Cập nhật code

```bash
./deploy.sh                       # build lại cả 2
ONLY=api ./deploy.sh              # chỉ BE
ONLY=fe ./deploy.sh               # chỉ FE
SKIP_BUILD=1 ./deploy.sh          # chỉ đổi Caddyfile / compose / ci-deploy.sh
SKIP_BUILD=1 PUSH_ENV=1 ./deploy.sh  # ghi đè .env trên server bằng .env.prod
```

Bình thường dùng CI (push vào `dev`); `deploy.sh` dành cho lần đầu và khi đổi `Caddyfile`,
compose, `ci-deploy.sh` hoặc `backup-db.sh` (script luôn đẩy kèm các file này, cài key CI và cron backup).
`.env` trên server do CI quản lý từ secret `SERVER_ENV`; `deploy.sh` **không** ghi đè
trừ khi `PUSH_ENV=1` hoặc server chưa có `.env` (lần đầu).

`deploy/.env.prod` sinh bởi `make-env.sh`: secret JWT + mật khẩu DB tạo 1 lần và giữ nguyên,
key Brevo / Anthropic / Google copy từ `BE/.env`. **Không commit file này.**

## Vận hành

```bash
ssh -i ~/.ssh/backlog-aws ubuntu@$(cat .server-ip)
cd backlog
docker compose ps
docker compose logs -f api
docker run --rm -it -v $PWD/rds-ca.pem:/rds-ca.pem:ro postgres:16-alpine psql "host=$(grep ^DB_HOST= .env | cut -d= -f2) dbname=backlog user=backlog sslmode=verify-full sslrootcert=/rds-ca.pem"   # psql vào RDS
./backup-db.sh                                   # backup DB ngay (dump + đẩy S3)
./rds-check.sh [db]                              # thử kết nối RDS bằng image api (Prisma + pg)
```

**DB:** RDS `taskboardly-drill` (db.t4g.micro, Single-AZ 2b, mã hoá, deletion protection, backup tự động 1 ngày lúc 17:00 UTC,
bảo trì CN 18:00 UTC). `.env`: `DB_HOST` = endpoint, `POSTGRES_PASSWORD` = mật khẩu user `backlog` trên RDS.
Kết nối bắt buộc TLS (`default.postgres16`), CA `rds-ca.pem` do `deploy.sh` tải về.

**Log lỗi:** API ghi lỗi (5xx, lỗi dịch vụ ngoài) vào `error.log` trong volume `backlog_logs_data`. CloudWatch Agent
(`cloudwatch-agent.json`, `deploy.sh` cài) đo RAM, swap, ổ `/` (namespace `CWAgent`) và đẩy lên log group `/taskboardly/api/error` (giữ 30 ngày). Metric filter
`api-errors` → alarm `taskboardly-api-errors` (≥ 1 lỗi/5 phút) → SNS `taskboardly-alerts` → email. Role cần
`CloudWatchAgentServerPolicy`. Xem lỗi: CloudWatch → Logs Insights, chọn log group:
`fields @timestamp, context, message | sort @timestamp desc | limit 20`.

**Tự phục hồi:** alarm EC2 `taskboardly-recover-system` (host hỏng → Recover), `taskboardly-reboot-instance` (OS treo → Reboot).
`watchdog.sh` (cron root mỗi phút, `/etc/cron.d/taskboardly-watchdog`): api không trả lời health 3 phút liền → restart,
tối đa 3 lần mỗi sự cố rồi dừng chờ người xử lý (bộ đếm xoá khi api ổn ≥ 30 phút); mỗi lần ghi `context: Watchdog`
vào `error.log` (→ email). Log: `/var/log/taskboardly-watchdog.log`; gỡ trạng thái dừng ngay: `sudo rm /run/taskboardly-watchdog/gave_up`.

## Backup database

`backup-db.sh` dump DB (`pg_dump -Fc`, từ RDS nếu `.env` có `DB_HOST`) ra `~/backlog/backups/`, đọc lại cả file để chắc dump không cụt, rồi:

| Khi nào | Lệnh | Lưu ở đâu |
|---|---|---|
| Mỗi đêm 02:00 giờ VN (cron do `deploy.sh` cài) | `backup-db.sh` | 3 bản local + `s3://taskboardly-uploads/backups/db/` |
| Trước mỗi lần CI chạy image api mới | `backup-db.sh predeploy` | 5 bản local (không đẩy S3, deploy không phụ thuộc S3) |

Dump fail thì CI dừng trước khi đổi image. Log cron: `~/backlog/backups/backup.log`.

Lớp bảo vệ khác: snapshot EBS mỗi ngày giữ 7 ngày (DLM default policy), AMI `taskboardly-20261124`
(chứa `.env`, không share), S3 versioning + lifecycle 30 ngày. Role `taskboardly-ec2-s3` chỉ được **ghi**
`backups/db/*` → dump trên S3 phải tải qua Console.

## Khôi phục

Diễn tập 28/11/2026: `pg_restore` 0,84 s; lấy file từ snapshot ~3 phút. RPO tới ~24 giờ (dump + snapshot mỗi ngày).
Lệnh chạy trên server trong `~/backlog` (ssh hoặc EC2 → Connect → EC2 Instance Connect).

**Ghi đè DB bằng dump** (mất mọi thay đổi sau giờ dump):

```bash
DUMP=backups/<file>.dump
docker compose stop api
docker run --rm -it -v $PWD/rds-ca.pem:/rds-ca.pem:ro -v $PWD/backups:/backups:ro postgres:16-alpine pg_restore --clean --if-exists --no-owner --no-privileges -d "host=$(grep ^DB_HOST= .env | cut -d= -f2) dbname=backlog user=backlog sslmode=verify-full sslrootcert=/rds-ca.pem" /$DUMP
docker compose start api
```

Ngoài dump: RDS → *Restore to point in time* (trong 1 ngày) tạo instance mới → đổi `DB_HOST` trong `.env` → `docker compose up -d api`.

**Quay về Postgres trên EC2** (volume cũ còn giữ): khôi phục `docker-compose.yml` và `.env` bản trước khi chuyển RDS
(`*.before-rds`), `docker compose --profile local-db up -d postgres`, rồi `docker compose up -d api`.
Mất dữ liệu ghi sau lúc chuyển, trừ khi dump RDS rồi nạp ngược vào Postgres cũ.

**Migration hỏng:** `SSH_ORIGINAL_COMMAND="rollback api" ~/backlog/ci-deploy.sh`, rồi khôi phục `*-predeploy.dump` mới nhất.

**Dump trên S3:** Console → S3 → `taskboardly-uploads/backups/db/` → Download (file đã xoá: bật *Show versions*), rồi
`scp -i ~/.ssh/backlog-aws <file>.dump ubuntu@16.176.125.226:~/backlog/backups/`.

**Lấy file từ snapshot:** Snapshots → *Create volume from snapshot* (gp3, **cùng AZ** `ap-southeast-2b`) → *Attach* `/dev/sdf`, rồi:

```bash
sudo mkdir -p /mnt/restore && sudo mount -o ro,noload /dev/nvme1n1p1 /mnt/restore
cp /mnt/restore/home/ubuntu/backlog/<file> /tmp/
cd ~ && sudo umount /mnt/restore
```

Xong thì *Detach* → *Delete volume*. Ổ phục hồi trùng LABEL/UUID ổ gốc: **không reboot khi còn gắn**.

**Mất cả server:** launch từ AMI (t3.micro, key `taskboardly`, SG `launch-wizard-1`, IAM profile `taskboardly-ec2-s3`,
metadata **V2 only, hop limit 2**) → associate Elastic IP `16.176.125.226` → khôi phục dump mới nhất từ S3 →
chạy lại workflow deploy BE/FE → `SKIP_BUILD=1 ./deploy.sh` (AMI tạo trước khi có CloudWatch Agent) →
kiểm tra `/api/v1/health` và `crontab -l`.

**Diễn tập** (DB tạm, không đụng DB thật):

```bash
DUMP=$(ls -t backups/*-daily.dump | head -1)
docker run -d --name pg-restore-drill --memory=256m -e POSTGRES_PASSWORD=drill -e POSTGRES_DB=drill postgres:16-alpine
until docker exec pg-restore-drill pg_isready -U postgres -q; do sleep 1; done
time docker exec -i pg-restore-drill pg_restore -U postgres -d drill --no-owner --no-privileges < "$DUMP"
docker exec pg-restore-drill psql -U postgres -d drill -c '\dt+'   # so với DB thật
docker rm -fv pg-restore-drill
```

## Lưu ý

- Google login: thêm `https://<domain>` vào *Authorized JavaScript origins* của OAuth client.
- Email (Brevo): link trong mail dùng `FRONTEND_URL` = `https://<domain>`.
- SSH: instance hiện tại dùng security group `launch-wizard-1`, port 22 mở cho mọi IP vì CI deploy
  qua SSH từ runner GitHub (IP thay đổi); chỉ đăng nhập bằng key. Đường `provision.sh` thì tạo
  `backlog-sg` với port 22 chỉ mở cho IP lúc chạy.
- File upload lưu ở S3 bucket `taskboardly-uploads` (`STORAGE_DRIVER=s3`), EC2 ghi bằng IAM role `taskboardly-ec2-s3` (không có access key trong `.env`; hop limit metadata = 2 để container lấy được credential). Chỉ `avatars/*` public; `attachments/*` private, tải qua link presigned. File mới nằm theo chủ sở hữu: `attachments/<mã card>/<uuid>.ext`, `avatars/<user id>/<uuid>.ext`; file cũ giữ nguyên chỗ cũ vì DB lưu key từng file.
- Dừng tốn tiền: Stop instance (vẫn tính EBS + IP ~$5.5/tháng); xoá hẳn: terminate instance + release Elastic IP.

## CI/CD (GitHub Actions)

Mỗi repo (`backlog-be`, `backlog-fe`) có `.github/workflows/ci-cd.yml`:

| Sự kiện | Chạy |
|---|---|
| PR vào `dev` | CI: lint → type check → unit test → build |
| Push / merge vào `dev` | CI, rồi **deploy** service đó lên EC2 |
| Actions → CI/CD → *Run workflow* | Như push (deploy lại tay) |

Deploy: build image trên runner → `docker save | gzip` qua SSH → (BE) `ci-deploy.sh env` ghi `.env`
từ secret `SERVER_ENV` → `ci-deploy.sh up` chạy image mới (giữ bản cũ là `:previous`, `.env.previous`)
→ health check qua HTTPS → lỗi thì `ci-deploy.sh rollback` (api: trả cả `.env` cũ).
`GET /api/v1/health` trả **503** khi Postgres hoặc Redis down (body vẫn có `services`), nên
`curl -f` trong CI fail và rollback đúng; chỉ 200 khi mọi dependency `up`.

Key SSH của CI: tạo một lần `ssh-keygen -t ed25519 -N '' -C backlog-ci -f ~/.ssh/backlog-ci`;
`deploy.sh` tự thêm `backlog-ci.pub` vào `authorized_keys` trên server với
`command="/home/ubuntu/backlog/ci-deploy.sh",no-pty,...` — chỉ chạy được `load|up|env|rollback`,
không mở shell. Sửa `ci-deploy.sh` → chạy `SKIP_BUILD=1 ./deploy.sh` để đẩy bản mới lên.
Port 22 trong security group phải mở cho GitHub runner (IP động → `0.0.0.0/0`); an toàn nhờ
key CI bị khoá command và Ubuntu AMI tắt `PasswordAuthentication`.
`env` từ chối nội dung không phải `KEY=VALUE`, thiếu `DOMAIN`/`POSTGRES_*`/`JWT_*`, hoặc đổi
`POSTGRES_USER|PASSWORD|DB` (Postgres chỉ đọc lúc tạo volume — đổi là api mất kết nối DB), hoặc lệch
`STORAGE_DRIVER` với server (đổi driver phải chuyển file; sửa `.env` trên server rồi cập nhật `SERVER_ENV` cho khớp).

Cấu hình mỗi repo (Settings → Secrets and variables → Actions):

| Loại | Tên | Giá trị |
|---|---|---|
| Secret | `EC2_HOST` | IP server |
| Secret | `EC2_SSH_KEY` | nội dung `~/.ssh/backlog-ci` (private key) |
| Secret (BE) | `SERVER_ENV` | toàn bộ `deploy/.env.prod` — **nguồn chuẩn** của `.env` trên server |
| Variable | `APP_URL` | `https://<domain>` |
| Variable (FE, tuỳ chọn) | `NEXT_PUBLIC_GOOGLE_CLIENT_ID` | OAuth client id |

Rollback tay: `ssh -i ~/.ssh/backlog-aws ubuntu@<ip> 'SSH_ORIGINAL_COMMAND="rollback api" backlog/ci-deploy.sh'`.
Đổi cấu hình server (key API, Client ID...): sửa `BE/.env` → `./make-env.sh <domain>` →
`xclip -selection clipboard < .env.prod` → dán vào secret `SERVER_ENV` của repo BE →
Actions → CI/CD → *Run workflow* trên `dev`. Đổi `DOMAIN` còn phải restart caddy (`deploy.sh`).
`deploy.sh` không ghi đè `.env` (trừ `PUSH_ENV=1`), nên không lo lệch với `SERVER_ENV`; nếu dùng
`PUSH_ENV=1` thì nhớ dán lại `.env.prod` vào secret để hai bên khớp.

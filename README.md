# Deploy Taskboardly lên AWS (EC2 + Docker Compose)

```
Internet ──443──▶ Caddy (HTTPS tự động)
                   ├─ /api/* /uploads/* /socket.io/* ─▶ api  (NestJS, migrate khi khởi động)
                   └─ còn lại ─────────────────────────▶ fe   (Next.js)
                  api ─▶ postgres 16, redis 7  (chỉ trong mạng docker, không mở port)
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
docker compose exec postgres psql -U backlog backlog
./backup-db.sh                                   # backup DB ngay (dump + đẩy S3)
```

## Backup database

`backup-db.sh` dump Postgres (`pg_dump -Fc`) ra `~/backlog/backups/`, đọc lại cả file để chắc dump không cụt, rồi:

| Khi nào | Lệnh | Lưu ở đâu |
|---|---|---|
| Mỗi đêm 02:00 giờ VN (cron do `deploy.sh` cài) | `backup-db.sh` | 3 bản local + `s3://taskboardly-uploads/backups/db/` |
| Trước mỗi lần CI chạy image api mới | `backup-db.sh predeploy` | 5 bản local (không đẩy S3, deploy không phụ thuộc S3) |

Dump fail thì CI dừng trước khi đổi image. Log cron: `~/backlog/backups/backup.log`.

### Các lớp bảo vệ dữ liệu

| Lớp | Cấu hình | Cứu được gì |
|---|---|---|
| Dump Postgres | `backup-db.sh` như trên | Dữ liệu DB, sạch (nhất quán) |
| Snapshot EBS | Data Lifecycle Manager, default policy `policy-06ad4a3fcc913cf2a`: mỗi ngày, giữ 7 ngày, gồm cả ổ gốc | Cả ổ: OS, `~/backlog` (`.env`, compose, dump local), volume Docker |
| AMI | `taskboardly-20261124` (`ami-08519106c88f49b9a`), tạo tay | Dựng nguyên máy mới. **Chứa `.env` — không bao giờ share AMI** |
| S3 versioning | Bật trên `taskboardly-uploads` | File upload và dump bị xoá nhầm còn giữ bản cũ 30 ngày |
| Lifecycle S3 | `expire-db-backups-30d` (prefix `backups/db/`, hết hạn bản hiện tại sau 30 ngày); `expire-noncurrent-30d` (cả bucket: xoá bản cũ sau 30 ngày, dọn delete marker, upload dở sau 7 ngày) | Giữ chi phí thấp |
| Mã hoá | S3: SSE-S3. EBS: *encryption by default* bật cho Sydney từ 27/11/2026 (ổ gốc hiện tại tạo trước đó nên **chưa mã hoá**) | |

Quyền của role `taskboardly-ec2-s3` (least privilege): `Put/Get/DeleteObject` trên `avatars/*` và
`attachments/*`; **chỉ `PutObject`** trên `backups/db/*`, không có `ListBucket`. Server ghi được dump
nhưng không đọc lại được, nên dump trên S3 phải tải qua Console (xem dưới). Đổi lại, server bị chiếm
quyền cũng không đọc trộm hay xoá hẳn được các bản dump cũ.

## Khôi phục (runbook)

Số đo từ lần diễn tập 26–28/11/2026 (DB ~74 MB, dump ~140 KB):

| Thao tác | Thời gian đo được |
|---|---|
| `pg_restore` bản dump vào Postgres | **0,84 s** |
| Tạo ổ từ snapshot → gắn → mount → lấy file | ~2–3 phút |
| Mất cả server, dựng lại từ AMI + dump | chưa diễn tập, ước tính 20–30 phút |

**RPO** (dữ liệu có thể mất): tới ~24 giờ, vì dump và snapshot đều chạy mỗi ngày một lần. Lần diễn tập
28/11 lúc chiều: mọi bảng khớp với bản dump 02:00, trừ `notifications` (238 thật / 227 trong dump) —
11 thông báo tạo sau 02:00 là phần sẽ mất nếu sự cố xảy ra lúc đó. Trước mỗi lần deploy api còn có bản
`predeploy`, nên mất dữ liệu do migration hỏng chỉ tính từ lúc deploy.

| Tình huống | Dùng | Mục |
|---|---|---|
| Lỡ xoá hoặc sửa sai dữ liệu trong app, server vẫn chạy | Dump local mới nhất | 1 |
| Migration hỏng sau deploy | `rollback api` + dump `predeploy` | 2 |
| Mất hoặc hỏng file trên server (`.env`, `Caddyfile`...) | Snapshot EBS | 3 |
| Mất cả server, hỏng ổ, terminate nhầm | AMI hoặc snapshot + dump trên S3 | 4 |
| Kiểm tra định kỳ dump có dùng được không | DB tạm | 6 |

Mọi lệnh chạy trên server trong `~/backlog`. Vào server bằng `ssh` (mục Vận hành) hoặc
EC2 → Instances → `taskboardly` → **Connect → EC2 Instance Connect** (CloudShell **không** phải server).

### 1. Khôi phục DB từ dump (ghi đè DB thật)

Mọi thay đổi sau giờ dump sẽ mất. Nếu chỉ cần lấy lại vài dòng, nạp vào DB tạm (mục 6) rồi chép
riêng phần cần thay vì ghi đè cả DB.

```bash
cd ~/backlog
ls -lt backups/                  # chọn file; tự tạo dump hiện tại trước: ./backup-db.sh predeploy
DUMP=backups/<file>.dump
docker compose stop api
docker compose exec -T postgres sh -c 'pg_restore -U "$POSTGRES_USER" -d "$POSTGRES_DB" --clean --if-exists' < "$DUMP"
docker compose start api
curl -fsS https://taskboardly.com/api/v1/health
```

### 2. Migration hỏng sau deploy

```bash
SSH_ORIGINAL_COMMAND="rollback api" ~/backlog/ci-deploy.sh   # quay về image :previous (kèm .env cũ)
```

Nếu migration đã đổi schema hoặc dữ liệu, khôi phục tiếp bản `*-predeploy.dump` mới nhất theo mục 1.

### 3. Lấy file từ snapshot EBS

1. **EC2 → Snapshots**: chọn bản mới nhất → **Actions → Create volume from snapshot**:
   gp3, 20 GiB, **cùng AZ với instance** (`ap-southeast-2b`), *Fast snapshot restore* tắt, tag `Name=restore-drill`.
2. **Volumes** → đợi *Available* → **Actions → Attach volume** → instance `taskboardly`, device `/dev/sdf`.
3. Trên server:

```bash
lsblk -o NAME,SIZE,LABEL,MOUNTPOINTS          # ổ mới là nvme1n1
sudo mkdir -p /mnt/restore
sudo mount -o ro,noload /dev/nvme1n1p1 /mnt/restore
cp /mnt/restore/home/ubuntu/backlog/<file> /tmp/   # chép ra chỗ khác, so sánh rồi mới thay file thật
cd ~ && sudo umount /mnt/restore
```

4. **Volumes** → ổ `restore-drill` → **Detach volume** (không dùng *Force detach*) → đợi *Available* → **Delete volume**.

Ổ phục hồi có cùng LABEL và UUID với ổ gốc (`cloudimg-rootfs`): **không reboot khi còn gắn**, vì máy có
thể boot nhầm vào ổ phục hồi. Ổ tạo từ snapshot đọc lần đầu chậm (*Initializing*: khối dữ liệu tải từ
S3 khi được đọc tới). Snapshot là crash-consistent — với dữ liệu Postgres, ưu tiên dump.

### 4. Mất cả server

1. **EC2 → AMIs** → `taskboardly-20261124` → **Launch instance from AMI** (hoặc Snapshots → bản mới
   nhất → *Create image* để có máy mới hơn):
   - t3.micro, key pair `taskboardly`, security group `launch-wizard-1`, AZ nào cũng được
   - Advanced details → IAM instance profile `taskboardly-ec2-s3`; *Metadata version* **V2 only**,
     *Metadata response hop limit* **2** (thiếu thì container api không lấy được quyền S3)
2. **Elastic IPs** → `16.176.125.226` → **Associate** với instance mới (DNS không phải đổi).
3. Máy mới mang dữ liệu và image của ngày tạo AMI. Lấy dump mới nhất từ S3 (mục 5) rồi khôi phục theo mục 1.
4. Chạy lại workflow deploy gần nhất của BE và FE trên GitHub Actions để đưa image mới nhất lên.
   CI tự `ssh-keyscan` nên không vướng host key mới; máy local thì chạy `ssh-keygen -R 16.176.125.226`.
5. Kiểm tra `https://taskboardly.com/api/v1/health`, đăng nhập thử, xem `crontab -l` còn dòng `backup-db.sh`.
6. Terminate máy cũ (nếu còn) sau khi máy mới chạy ổn.

### 5. Lấy dump từ S3

Server không có quyền đọc `backups/db/`, nên tải bằng tài khoản Console:

1. **S3 → `taskboardly-uploads` → `backups/db/`** → chọn file → **Download**.
   File đã bị xoá nhầm: bật **Show versions** để thấy và tải bản cũ.
2. Đẩy lên server:

```bash
scp -i ~/.ssh/backlog-aws <file>.dump ubuntu@16.176.125.226:~/backlog/backups/
```

### 6. Diễn tập: nạp dump vào DB tạm (không đụng DB thật)

Nên chạy mỗi tháng một lần và trước khi đổi hạ tầng DB.

```bash
cd ~/backlog && DUMP=$(ls -t backups/*-daily.dump | head -1)
cat > /tmp/count.sql <<'EOF'
SELECT table_name,
       (xpath('/row/c/text()', query_to_xml(format('select count(*) as c from public.%I', table_name), false, true, '')))[1]::text::int
FROM information_schema.tables
WHERE table_schema = 'public' AND table_type = 'BASE TABLE'
ORDER BY 1;
EOF
# Postgres tạm cùng phiên bản, không mở port, giới hạn RAM
docker run -d --name pg-restore-drill --memory=256m -e POSTGRES_PASSWORD=drill -e POSTGRES_DB=drill \
  postgres:16-alpine -c shared_buffers=32MB
until docker exec pg-restore-drill pg_isready -U postgres -q; do sleep 1; done
time docker exec -i pg-restore-drill pg_restore -U postgres -d drill --no-owner --no-privileges < "$DUMP"
# So số dòng từng bảng: thật vs khôi phục
docker compose exec -T postgres sh -c 'psql -U "$POSTGRES_USER" -d "$POSTGRES_DB" -At -F" "' < /tmp/count.sql > /tmp/live.txt
docker exec -i pg-restore-drill psql -U postgres -d drill -At -F' ' < /tmp/count.sql > /tmp/restore.txt
(echo "BANG THAT KHOIPHUC"; join /tmp/live.txt /tmp/restore.txt) | column -t
# Dọn dẹp: container tạm chứa bản sao dữ liệu người dùng
docker rm -fv pg-restore-drill && rm -f /tmp/count.sql /tmp/live.txt /tmp/restore.txt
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

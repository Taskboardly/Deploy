#!/bin/bash
# Watchdog API: cron (root) gọi mỗi phút. API không trả lời /api/v1/health 3 lần liền → restart container.
# Có trả lời (kể cả 503 vì Postgres/Redis) = process còn sống → không restart.
# Bộ đếm sự cố chỉ xoá khi api chạy ổn ≥ 30 phút sau lần restart gần nhất (tránh restart vòng lặp).
# Bỏ qua khi container không chạy hoặc vừa khởi động < 3 phút (deploy, migrate, reboot).
# Mỗi sự cố restart tối đa 3 lần; vẫn không trả lời thì dừng, chờ người xử lý.
# Mỗi lần restart và lúc dừng đều ghi 1 dòng vào error.log → alarm api-errors gửi email.
set -uo pipefail
STATE=${STATE:-/run/taskboardly-watchdog}
mkdir -p "$STATE"
exec 9>"$STATE/lock"
flock -n 9 || exit 0

C=backlog-api-1
LOG=${LOG:-/var/log/taskboardly-watchdog.log}
ERROR_LOG=${ERROR_LOG:-/var/lib/docker/volumes/backlog_logs_data/_data/error.log}
FAILS_TO_RESTART=3 GRACE=180 MAX_RESTARTS=3 STABLE=1800
now=$(date +%s)
log() { echo "$(date -u +%FT%TZ) $*" >>"$LOG"; }
num() { cat "$STATE/$1" 2>/dev/null || echo 0; }
alert() { printf '{"timestamp":"%s","level":"error","context":"Watchdog","message":"%s"}\n' "$(date -u +%FT%T.000Z)" "$1" >>"$ERROR_LOG"; }

read -r running started ip < <(docker inspect -f \
  '{{.State.Running}} {{.State.StartedAt}} {{range .NetworkSettings.Networks}}{{.IPAddress}}{{end}}' "$C" 2>/dev/null) \
  || { echo 0 >"$STATE/fails"; exit 0; }
if [ "$running" != true ] || [ -z "$ip" ] || [ $((now - $(date -d "$started" +%s))) -lt $GRACE ]; then
  echo 0 >"$STATE/fails"; exit 0
fi

code=$(curl -s -o /dev/null -m 10 -w '%{http_code}' "http://$ip:3000/api/v1/health")
if [ "$code" != 000 ]; then
  [ "$(num fails)" -gt 0 ] && log "api trả lời lại (HTTP $code)"
  echo 0 >"$STATE/fails"
  if [ "$(num restarts)" -gt 0 ] && [ $((now - $(num last_restart))) -ge $STABLE ]; then
    log "api ổn định $((STABLE / 60)) phút sau lần restart cuối, xoá bộ đếm sự cố"
    echo 0 >"$STATE/restarts"; rm -f "$STATE/gave_up"
  fi
  exit 0
fi

[ -f "$STATE/gave_up" ] && exit 0   # đã dừng, chờ người xử lý (tự gỡ khi api ổn định trở lại)
fails=$(( $(num fails) + 1 ))
echo "$fails" >"$STATE/fails"
log "api không trả lời ($fails/$FAILS_TO_RESTART)"
[ "$fails" -ge $FAILS_TO_RESTART ] || exit 0
echo 0 >"$STATE/fails"

restarts=$(num restarts)
if [ "$restarts" -ge $MAX_RESTARTS ]; then
  touch "$STATE/gave_up"
  log "đã restart $restarts lần không thành công, dừng tự restart — cần người xử lý"
  alert "API vẫn không trả lời sau $restarts lần restart, watchdog đã dừng: cần người xử lý"
  exit 0
fi
restarts=$((restarts + 1))
echo "$restarts" >"$STATE/restarts"; echo "$now" >"$STATE/last_restart"
log "restart $C (lần $restarts/$MAX_RESTARTS)"
alert "API không trả lời health $FAILS_TO_RESTART lần liền, đã restart container (lần $restarts/$MAX_RESTARTS)"
docker restart "$C" >/dev/null 2>>"$LOG" || log "restart lỗi"

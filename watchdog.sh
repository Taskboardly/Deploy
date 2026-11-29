#!/bin/bash
# Watchdog API: cron (root) gọi mỗi phút. API không trả lời /api/v1/health 3 lần liền → restart container.
# Có trả lời (kể cả 503 vì Postgres/Redis) = process còn sống → không restart.
# Bỏ qua khi container không chạy hoặc vừa khởi động < 3 phút (deploy, migrate, reboot).
# Restart tối đa 1 lần / 30 phút. Mỗi lần restart ghi 1 dòng vào error.log → alarm api-errors gửi email.
set -uo pipefail
STATE=${STATE:-/run/taskboardly-watchdog}
mkdir -p "$STATE"
exec 9>"$STATE/lock"
flock -n 9 || exit 0

C=backlog-api-1
LOG=${LOG:-/var/log/taskboardly-watchdog.log}
ERROR_LOG=${ERROR_LOG:-/var/lib/docker/volumes/backlog_logs_data/_data/error.log}
FAILS_TO_RESTART=3 GRACE=180 COOLDOWN=1800
now=$(date +%s)
log() { echo "$(date -u +%FT%TZ) $*" >>"$LOG"; }

read -r running started ip < <(docker inspect -f \
  '{{.State.Running}} {{.State.StartedAt}} {{range .NetworkSettings.Networks}}{{.IPAddress}}{{end}}' "$C" 2>/dev/null) \
  || { echo 0 >"$STATE/fails"; exit 0; }
if [ "$running" != true ] || [ -z "$ip" ] || [ $((now - $(date -d "$started" +%s))) -lt $GRACE ]; then
  echo 0 >"$STATE/fails"; exit 0
fi

code=$(curl -s -o /dev/null -m 10 -w '%{http_code}' "http://$ip:3000/api/v1/health")
if [ "$code" != 000 ]; then
  [ "$(cat "$STATE/fails" 2>/dev/null || echo 0)" -gt 0 ] && log "api trả lời lại (HTTP $code)"
  echo 0 >"$STATE/fails"; exit 0
fi

fails=$(( $(cat "$STATE/fails" 2>/dev/null || echo 0) + 1 ))
echo "$fails" >"$STATE/fails"
log "api không trả lời ($fails/$FAILS_TO_RESTART)"
[ "$fails" -ge $FAILS_TO_RESTART ] || exit 0

last=$(cat "$STATE/last_restart" 2>/dev/null || echo 0)
if [ $((now - last)) -lt $COOLDOWN ]; then
  log "bỏ qua restart: đã restart lúc $(date -u -d "@$last" +%TZ), chờ người xử lý"; exit 0
fi
echo "$now" >"$STATE/last_restart"
echo 0 >"$STATE/fails"
log "restart $C"
printf '{"timestamp":"%s","level":"error","context":"Watchdog","message":"API không trả lời health %s lần liền, đã restart container"}\n' \
  "$(date -u +%FT%T.000Z)" "$FAILS_TO_RESTART" >>"$ERROR_LOG"
docker restart "$C" >/dev/null 2>>"$LOG" || log "restart lỗi"

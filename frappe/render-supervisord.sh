#!/bin/bash
# Prints the Supervisor program config. Every process is sized or switched by env vars,
# so users can trade idle memory against capacity from Railway's variables.
set -euo pipefail

BENCH=/home/frappe/frappe-bench
GUNICORN_WORKERS="${GUNICORN_WORKERS:-1}"
GUNICORN_THREADS="${GUNICORN_THREADS:-4}"
GUNICORN_TIMEOUT="${GUNICORN_TIMEOUT:-120}"
# Same recycling defaults bench generates; bounds slow memory growth from long-lived workers.
GUNICORN_MAX_REQUESTS="${GUNICORN_MAX_REQUESTS:-5000}"
GUNICORN_MAX_REQUESTS_JITTER="${GUNICORN_MAX_REQUESTS_JITTER:-500}"
# auto: preload only with 2+ workers. With 1 worker, preload just duplicates the app in the master (~25MB).
GUNICORN_PRELOAD="${GUNICORN_PRELOAD:-auto}"
# Groups separated by ';' each get one worker process; queues inside a group by ','.
WORKER_QUEUES="${WORKER_QUEUES-short,default,long}"
ENABLE_SCHEDULER="${ENABLE_SCHEDULER:-1}"
ENABLE_SOCKETIO="${ENABLE_SOCKETIO:-1}"
NGINX_WORKER_PROCESSES="${NGINX_WORKER_PROCESSES:-1}"
EMBEDDED_REDIS="${EMBEDDED_REDIS:-off}"
REDIS_MAXMEMORY="${REDIS_MAXMEMORY:-0}"
REDIS_MAXMEMORY_POLICY="${REDIS_MAXMEMORY_POLICY:-allkeys-lru}"
REDIS_HZ="${REDIS_HZ:-1}"

is_true() { [[ "${1,,}" =~ ^(1|true|yes|on)$ ]]; }

program() {
  local name=$1 user=$2 priority=$3; shift 3
  cat <<EOF
[program:$name]
command=$*
directory=$BENCH
user=$user
autostart=true
autorestart=true
stopasgroup=true
killasgroup=true
stdout_logfile=/dev/stdout
stdout_logfile_maxbytes=0
stderr_logfile=/dev/stderr
stderr_logfile_maxbytes=0
priority=$priority

EOF
}

cat <<EOF
[supervisord]
nodaemon=true
user=root
logfile=/dev/null
logfile_maxbytes=0
pidfile=/tmp/supervisord.pid

EOF

if [ "$EMBEDDED_REDIS" = on ]; then
  redis_dir=$BENCH/sites/.redis
  redis_persist=(--save "''" --appendonly no)
  if is_true "${EMBEDDED_REDIS_PERSIST:-0}"; then
    redis_persist=(--dir "$redis_dir" --save "''" --appendonly yes)
  fi
  program redis frappe 10 redis-server --port 6379 --bind 127.0.0.1 "${redis_persist[@]}" \
    --maxmemory "$REDIS_MAXMEMORY"  --maxmemory-policy "$REDIS_MAXMEMORY_POLICY" --hz "$REDIS_HZ" --logfile "''"
fi

if [ "$GUNICORN_PRELOAD" = auto ]; then
  if [ "$GUNICORN_WORKERS" -gt 1 ]; then GUNICORN_PRELOAD=1; else GUNICORN_PRELOAD=0; fi
fi
preload=()
if is_true "$GUNICORN_PRELOAD"; then preload=(--preload); fi

program backend frappe 20 "$BENCH/env/bin/gunicorn" \
  --chdir="$BENCH/sites" --bind=127.0.0.1:8000 \
  --workers="$GUNICORN_WORKERS" --threads="$GUNICORN_THREADS" --worker-class=gthread \
  --worker-tmp-dir=/dev/shm --timeout="$GUNICORN_TIMEOUT" \
  --max-requests="$GUNICORN_MAX_REQUESTS" --max-requests-jitter="$GUNICORN_MAX_REQUESTS_JITTER" \
  "${preload[@]}" frappe.app:application

if is_true "$ENABLE_SOCKETIO"; then
  program websocket frappe 20 node "$BENCH/apps/frappe/socketio.js"
fi

i=0
IFS=';' read -ra groups <<< "$WORKER_QUEUES"
for queues in "${groups[@]}"; do
  queues="${queues// /}"
  [ -n "$queues" ] || continue
  i=$((i + 1))
  program "worker-$i" frappe 20 bench worker --queue "$queues"
done
if [ "$i" = 0 ]; then
  echo "WARNING: WORKER_QUEUES is empty; background jobs will queue up and never run." >&2
fi

if is_true "$ENABLE_SCHEDULER"; then
  program scheduler frappe 20 bench schedule
fi

sed -i "s/^worker_processes .*/worker_processes $NGINX_WORKER_PROCESSES;/" /etc/nginx/nginx.conf
program frontend root 30 /usr/local/bin/nginx-entrypoint.sh

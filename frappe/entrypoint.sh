#!/bin/bash
set -euo pipefail

: "${DB_HOST:?DB_HOST is required}"
: "${DB_ROOT_PASSWORD:?DB_ROOT_PASSWORD is required}"
: "${REDIS_URL:?REDIS_URL is required}"
: "${ADMIN_PASSWORD:?ADMIN_PASSWORD is required}"

SITE_NAME="${SITE_NAME:-frontend}"
DB_PORT="${DB_PORT:-3306}"
BENCH="/home/frappe/frappe-bench"
cd "$BENCH"

# Single-site template behind Railway's TLS proxy.
export FRAPPE_SITE_NAME_HEADER="${FRAPPE_SITE_NAME_HEADER:-$SITE_NAME}"
export BACKEND="${BACKEND:-127.0.0.1:8000}"
export SOCKETIO="${SOCKETIO:-127.0.0.1:9000}"
export NGINX_LISTEN_PORT="${NGINX_LISTEN_PORT:-${PORT:-8080}}"
export TRUST_UPSTREAM_FORWARDED_PROTO="${TRUST_UPSTREAM_FORWARDED_PROTO:-on}"
export FORWARDED_ALLOW_IPS="${FORWARDED_ALLOW_IPS:-127.0.0.1,::1}"

# Lean resource defaults for Railway pay-per-MB/vCPU billing (all overridable via env vars).
export MALLOC_ARENA_MAX="${MALLOC_ARENA_MAX:-2}"
export GUNICORN_WORKERS="${GUNICORN_WORKERS:-1}"
export GUNICORN_THREADS="${GUNICORN_THREADS:-4}"
export GUNICORN_CMD_ARGS="${GUNICORN_CMD_ARGS:---max-requests 1000 --max-requests-jitter 100}"
export SOCKETIO_MAX_OLD_SPACE_SIZE="${SOCKETIO_MAX_OLD_SPACE_SIZE:-128}"
CLIENT_CACHE_MAX_BYTES="${CLIENT_CACHE_MAX_BYTES:-33554432}"

# One prioritized worker (short -> default -> long) saves a full Python process; opt into a dedicated long worker.
case "${ENABLE_LONG_WORKER:-false}" in
  1|true|TRUE|yes|YES)
    export WORKER_QUEUES="${WORKER_QUEUES:-short,default}"
    export LONG_WORKER_AUTOSTART="true"
    ;;
  *)
    export WORKER_QUEUES="${WORKER_QUEUES:-short,default,long}"
    export LONG_WORKER_AUTOSTART="false"
    ;;
esac

# Railway mounts fresh volumes as root:root; avoid recursing on every boot once owned by frappe.
fix_volume_ownership() {
  local dir="$1"
  local expected
  expected="$(id -u frappe):$(id -g frappe)"
  mkdir -p "$dir"
  if [ "$(stat -c '%u:%g' "$dir")" != "$expected" ]; then
    chown -R frappe:frappe "$dir"
  fi
}

wait_for_dependencies() {
  DB_HOST="$DB_HOST" \
  DB_PORT="$DB_PORT" \
  REDIS_URL="$REDIS_URL" \
  REDIS_CACHE_URL="${REDIS_CACHE_URL:-}" \
  REDIS_QUEUE_URL="${REDIS_QUEUE_URL:-}" \
  python3 - <<'PY'
import os
import socket
import sys
import time
from urllib.parse import urlparse


def wait_tcp(name: str, host: str, port: int, timeout: int = 180) -> None:
    deadline = time.monotonic() + timeout
    last_err = None
    while time.monotonic() < deadline:
        try:
            with socket.create_connection((host, port), timeout=5):
                return
        except OSError as exc:
            last_err = exc
            time.sleep(1)
    sys.stderr.write(f"Timed out waiting for {name} ({host}:{port}): {last_err}\n")
    sys.exit(1)


wait_tcp("mariadb", os.environ["DB_HOST"], int(os.environ["DB_PORT"]))

seen = set()
for key in ("REDIS_URL", "REDIS_CACHE_URL", "REDIS_QUEUE_URL"):
    raw = os.environ.get(key, "").strip()
    if not raw:
        continue
    parsed = urlparse(raw)
    if not parsed.hostname:
        sys.stderr.write(f"Invalid Redis URL in {key}\n")
        sys.exit(1)
    target = (parsed.hostname, parsed.port or 6379)
    if target not in seen:
        seen.add(target)
        wait_tcp(key.lower(), target[0], target[1])
PY
}

write_common_config() {
  runuser -u frappe -- env \
    DB_HOST="$DB_HOST" \
    DB_PORT="$DB_PORT" \
    REDIS_URL="$REDIS_URL" \
    REDIS_CACHE_URL="${REDIS_CACHE_URL:-}" \
    REDIS_QUEUE_URL="${REDIS_QUEUE_URL:-}" \
    SITE_NAME="$SITE_NAME" \
    CLIENT_CACHE_MAX_BYTES="$CLIENT_CACHE_MAX_BYTES" \
    python3 - <<'PY'
import json
import os
from pathlib import Path
from urllib.parse import urlparse, urlunparse


def with_db(url: str, db: int) -> str:
    parsed = urlparse(url)
    # Respect an explicit DB index if the user configured one (e.g. redis://host:6379/2).
    if parsed.path not in ("", "/"):
        return url
    return urlunparse(parsed._replace(path=f"/{db}"))


def write_json_atomic(path: Path, data: dict) -> None:
    tmp = path.with_suffix(path.suffix + ".tmp")
    tmp.write_text(json.dumps(data, indent=1) + "\n")
    os.replace(tmp, path)


redis_url = os.environ["REDIS_URL"]
redis_cache = os.environ.get("REDIS_CACHE_URL") or with_db(redis_url, 0)
redis_queue = os.environ.get("REDIS_QUEUE_URL") or with_db(redis_url, 1)

config_path = Path("sites/common_site_config.json")
config = json.loads(config_path.read_text()) if config_path.exists() and config_path.stat().st_size > 0 else {}
config.update({
    "db_host": os.environ["DB_HOST"],
    "db_port": int(os.environ["DB_PORT"]),
    "redis_cache": redis_cache,
    "redis_queue": redis_queue,
    "redis_socketio": redis_queue,
    "socketio_port": 9000,
    "default_site": os.environ["SITE_NAME"],
    "client_cache_max_bytes": int(os.environ["CLIENT_CACHE_MAX_BYTES"]),
})

for chromium in ("/usr/lib/chromium/chromium-headless-shell", "/usr/bin/chromium-headless-shell"):
    if Path(chromium).exists():
        config["chromium_path"] = chromium
        break

write_json_atomic(config_path, config)
# Remove deprecated currentsite.txt so Frappe v16 bench_helper does not warn.
Path("sites/currentsite.txt").unlink(missing_ok=True)
PY
}

sync_host_name() {
  local effective_host_name="${HOST_NAME:-${RAILWAY_PUBLIC_DOMAIN:+https://$RAILWAY_PUBLIC_DOMAIN}}"
  [ -n "$effective_host_name" ] || return 0

  runuser -u frappe -- env \
    SITE_CONFIG="sites/$SITE_NAME/site_config.json" \
    EFFECTIVE_HOST_NAME="$effective_host_name" \
    python3 - <<'PY'
import json
import os
from pathlib import Path

path = Path(os.environ["SITE_CONFIG"])
config = json.loads(path.read_text())
config["host_name"] = os.environ["EFFECTIVE_HOST_NAME"].rstrip("/")
tmp = path.with_suffix(path.suffix + ".tmp")
tmp.write_text(json.dumps(config, indent=1) + "\n")
os.replace(tmp, path)
PY
}

fix_volume_ownership sites
fix_volume_ownership logs
fix_volume_ownership config
chown frappe:frappe sites/apps.txt sites/common_site_config.json 2>/dev/null || true

if [ ! -L sites/assets ] || [ "$(readlink sites/assets)" != "$BENCH/assets" ]; then
  rm -rf sites/assets
  runuser -u frappe -- ln -s "$BENCH/assets" sites/assets
fi

wait_for_dependencies

# Preserve build-time apps.txt order (frappe first) instead of alphabetical directory listing.
if [ -s "$BENCH/apps.txt" ]; then
  runuser -u frappe -- cp "$BENCH/apps.txt" sites/apps.txt
else
  runuser -u frappe -- bash -c '{ echo frappe; ls -1 apps | grep -vxF frappe || true; } > sites/apps.txt'
fi

write_common_config

if [ ! -f "sites/$SITE_NAME/site_config.json" ]; then
  runuser -u frappe -- bench new-site "$SITE_NAME" \
    --mariadb-user-host-login-scope='%' \
    --admin-password "$ADMIN_PASSWORD" \
    --db-root-username root \
    --db-root-password "$DB_ROOT_PASSWORD" \
    --no-mariadb-socket
else
  runuser -u frappe -- bench --site "$SITE_NAME" migrate
fi

sync_host_name

# install-app skips apps already installed on the site.
if [ -s frappe_apps.txt ]; then
  mapfile -t apps < <(grep -v '^[[:space:]]*$' frappe_apps.txt || true)
  if [ "${#apps[@]}" -gt 0 ]; then
    runuser -u frappe -- bench --site "$SITE_NAME" install-app "${apps[@]}"
  fi
fi

runuser -u frappe -- bench --site "$SITE_NAME" clear-cache
runuser -u frappe -- bench --site "$SITE_NAME" clear-website-cache

rm -f /tmp/supervisor-fatal
/usr/bin/supervisord -c /etc/supervisor/supervisord.conf &
sup_pid=$!

stopping=0
trap 'stopping=1; kill -TERM "$sup_pid" 2>/dev/null || true' TERM INT

status=0
wait "$sup_pid" || status=$?
wait "$sup_pid" 2>/dev/null || true

if [ -f /tmp/supervisor-fatal ]; then
  exit 1
fi
if [ "$stopping" -eq 1 ]; then
  exit 0
fi
exit "$status"

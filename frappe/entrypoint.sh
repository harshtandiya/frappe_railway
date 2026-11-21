#!/bin/bash
set -euo pipefail

: "${ADMIN_PASSWORD:?ADMIN_PASSWORD is required}"

BENCH=/home/frappe/frappe-bench
export SITE_NAME="${SITE_NAME:-frontend}"
# Only read when the site is first created; an existing site keeps its db_type.
DB_TYPE="${DB_TYPE:-mariadb}"
DB_PORT="${DB_PORT:-3306}"
# off: use REDIS_URL. on: run Redis inside this container. auto: on when REDIS_URL is unset.
EMBEDDED_REDIS="${EMBEDDED_REDIS:-auto}"
# auto: migrate only when the image changed since the last successful migrate.
MIGRATE_ON_BOOT="${MIGRATE_ON_BOOT:-auto}"
# Single-site template: nginx defaults this to $host, which won't match the site on Railway's domain.
export FRAPPE_SITE_NAME_HEADER="${FRAPPE_SITE_NAME_HEADER:-$SITE_NAME}"
cd "$BENCH"

is_true() { [[ "${1,,}" =~ ^(1|true|yes|on)$ ]]; }
as_frappe() { runuser -u frappe -- "$@"; }

mkdir -p sites logs
chown -R frappe:frappe sites logs
rm -rf sites/assets
ln -s "$BENCH/assets" sites/assets

site_config="sites/$SITE_NAME/site_config.json"
if [ -f "$site_config" ]; then
  DB_TYPE="$(env/bin/python -c 'import json,sys; print(json.load(open(sys.argv[1])).get("db_type","mariadb"))' "$site_config")"
fi

if [ "$EMBEDDED_REDIS" = auto ]; then
  if [ -n "${REDIS_URL:-}" ]; then EMBEDDED_REDIS=off; else EMBEDDED_REDIS=on; fi
fi
if is_true "$EMBEDDED_REDIS"; then
  export REDIS_URL="redis://127.0.0.1:6379"
  export EMBEDDED_REDIS=on
else
  : "${REDIS_URL:?REDIS_URL is required unless EMBEDDED_REDIS is on}"
  export EMBEDDED_REDIS=off
fi

if [ "$DB_TYPE" = mariadb ]; then
  : "${DB_HOST:?DB_HOST is required for DB_TYPE=mariadb}"
  : "${DB_ROOT_PASSWORD:?DB_ROOT_PASSWORD is required for DB_TYPE=mariadb}"
  wait-for-it -q -t 180 "$DB_HOST:$DB_PORT"
fi

# Supervisor's config is rendered from env, so every process can be resized or turned off.
/usr/local/bin/render-supervisord > /etc/supervisor/conf.d/frappe.conf

if [ "$EMBEDDED_REDIS" = on ]; then
  # Boot steps need Redis before Supervisor starts; Supervisor owns it afterwards.
  redis_persist=(--appendonly no)
  if is_true "${EMBEDDED_REDIS_PERSIST:-0}"; then
    mkdir -p sites/.redis && chown frappe:frappe sites/.redis
    redis_persist=(--dir "$BENCH/sites/.redis" --appendonly yes)
  fi
  as_frappe redis-server --port 6379 --bind 127.0.0.1 --save '' "${redis_persist[@]}" \
    --daemonize yes --pidfile /tmp/redis-boot.pid --logfile ''
else
  redis_host="${REDIS_URL#*://}"
  redis_host="${redis_host##*@}"
  redis_host="${redis_host%%/*}"
  wait-for-it -q -t 180 "$redis_host"
fi

ls -1 apps > sites/apps.txt
chown frappe:frappe sites/apps.txt

# One Python process instead of a `bench set-config` per key keeps boot fast.
as_frappe env/bin/python - <<'PY'
import json, os
path = "sites/common_site_config.json"
try:
    with open(path) as f:
        conf = json.load(f)
except (FileNotFoundError, ValueError):
    conf = {}
redis = os.environ["REDIS_URL"]
conf.update(
    redis_cache=redis,
    redis_queue=redis,
    redis_socketio=redis,
    socketio_port=9000,
    chromium_path="/usr/bin/chromium-headless-shell",
    default_site=os.environ["SITE_NAME"],
)
if os.environ.get("DB_HOST"):
    conf.update(db_host=os.environ["DB_HOST"], db_port=int(os.environ.get("DB_PORT") or 3306))
tick = os.environ.get("SCHEDULER_TICK_INTERVAL")
if tick:
    conf["scheduler_tick_interval"] = int(tick)
else:
    conf.pop("scheduler_tick_interval", None)
with open(path, "w") as f:
    json.dump(conf, f, indent=1, sort_keys=True)
PY

build_id="$(cat "$BENCH/.build-id")"
migrated_stamp="sites/$SITE_NAME/.migrated-build-id"
if [ ! -f "$site_config" ]; then
  if [ "$DB_TYPE" = sqlite ]; then
    as_frappe bench new-site "$SITE_NAME" --db-type sqlite --admin-password "$ADMIN_PASSWORD"
  else
    as_frappe bench new-site "$SITE_NAME" \
      --db-type "$DB_TYPE" \
      --mariadb-user-host-login-scope='%' \
      --admin-password "$ADMIN_PASSWORD" \
      --db-root-username root \
      --db-root-password "$DB_ROOT_PASSWORD" \
      --no-mariadb-socket
  fi
  needs_migrate=0
elif [ "$MIGRATE_ON_BOOT" = always ]; then
  needs_migrate=1
elif [ "$MIGRATE_ON_BOOT" = never ]; then
  needs_migrate=0
elif [ "$(cat "$migrated_stamp" 2>/dev/null)" != "$build_id" ]; then
  needs_migrate=1
else
  needs_migrate=0
fi
if [ "$needs_migrate" = 1 ]; then
  as_frappe bench --site "$SITE_NAME" migrate
fi
# install-app skips apps already on the site, so this is safe on every boot.
if [ -s frappe_apps.txt ]; then
  as_frappe bench --site "$SITE_NAME" install-app $(cat frappe_apps.txt)
fi
if [ "$needs_migrate" = 1 ] || [ ! -f "$migrated_stamp" ]; then
  # migrate already clears the cache; a new site has none.
  as_frappe bash -c "echo '$build_id' > '$migrated_stamp'"
else
  # Cache can be stale after a config change or a restart of an external Redis.
  as_frappe bench --site "$SITE_NAME" clear-cache
fi

if [ "$EMBEDDED_REDIS" = on ]; then
  redis-cli -p 6379 shutdown >/dev/null 2>&1 || true
  while [ -e /tmp/redis-boot.pid ] && kill -0 "$(cat /tmp/redis-boot.pid)" 2>/dev/null; do sleep 0.2; done
fi
exec /usr/bin/supervisord -c /etc/supervisor/supervisord.conf

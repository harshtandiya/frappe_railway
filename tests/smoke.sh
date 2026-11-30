#!/usr/bin/env bash
set -euo pipefail

# End-to-end Docker smoke test for mariadb, redis, and frappe images.
FRAPPE_IMAGE="${FRAPPE_IMAGE:-frappe-railway-frappe:ci}"
MARIADB_IMAGE="${MARIADB_IMAGE:-frappe-railway-mariadb:ci}"
REDIS_IMAGE="${REDIS_IMAGE:-frappe-railway-redis:ci}"

NETWORK="frappe-ci-net"
VOL_MARIADB="frappe-ci-mariadb"
VOL_REDIS="frappe-ci-redis"
VOL_SITES="frappe-ci-sites"
VOL_LOGS="frappe-ci-logs"

failed=1

cleanup() {
  if [ "$failed" -ne 0 ]; then
    echo "::group::Failure diagnostics (container logs)"
    for name in ci-mariadb ci-redis ci-redis-auth ci-frappe; do
      if docker ps -a --format '{{.Names}}' | grep -qxF "$name"; then
        echo "--- logs: $name ---"
        docker logs --tail 200 "$name" 2>&1 || true
      fi
    done
    echo "::endgroup::"
  fi

  docker rm -f ci-frappe ci-redis ci-redis-auth ci-mariadb >/dev/null 2>&1 || true
  docker volume rm -f "$VOL_SITES" "$VOL_LOGS" "$VOL_REDIS" "$VOL_MARIADB" >/dev/null 2>&1 || true
  docker network rm "$NETWORK" >/dev/null 2>&1 || true
}
trap cleanup EXIT

assert_eq() {
  local label="$1" actual="$2" expected="$3"
  if [ "$actual" != "$expected" ]; then
    echo "FAIL [$label]: expected '$expected', got '$actual'" >&2
    exit 1
  fi
  echo "OK   [$label] = $actual"
}

wait_for_frappe_ping() {
  local timeout="$1"
  local deadline=$((SECONDS + timeout))
  while [ "$SECONDS" -lt "$deadline" ]; do
    if [ "$(docker inspect -f '{{.State.Running}}' ci-frappe 2>/dev/null || echo false)" != "true" ]; then
      echo "FAIL: ci-frappe exited unexpectedly before becoming healthy" >&2
      exit 1
    fi
    if resp="$(curl -fsS --max-time 5 http://127.0.0.1:8080/api/method/ping 2>/dev/null)" \
      && printf '%s' "$resp" | grep -Fq '"pong"'; then
      echo "OK   [/api/method/ping] = $resp"
      return 0
    fi
    sleep 3
  done
  echo "FAIL: timed out after ${timeout}s waiting for Frappe /api/method/ping" >&2
  exit 1
}

verify_mariadb() {
  echo "==> Starting MariaDB ($MARIADB_IMAGE)"
  docker run -d --name ci-mariadb --network "$NETWORK" \
    -v "$VOL_MARIADB:/var/lib/mysql" \
    -e MARIADB_ROOT_PASSWORD=ci_root_pass \
    "$MARIADB_IMAGE" >/dev/null

  local deadline=$((SECONDS + 90))
  until docker exec ci-mariadb mariadb -uroot -pci_root_pass -NBe "SELECT 1" >/dev/null 2>&1; do
    if [ "$SECONDS" -ge "$deadline" ]; then
      echo "FAIL: MariaDB did not become ready" >&2
      exit 1
    fi
    sleep 2
  done

  assert_eq "mariadb innodb_snapshot_isolation" \
    "$(docker exec ci-mariadb mariadb -uroot -pci_root_pass -NBe 'SELECT @@innodb_snapshot_isolation')" "0"
  assert_eq "mariadb character_set_server" \
    "$(docker exec ci-mariadb mariadb -uroot -pci_root_pass -NBe 'SELECT @@character_set_server')" "utf8mb4"
  assert_eq "mariadb collation_server" \
    "$(docker exec ci-mariadb mariadb -uroot -pci_root_pass -NBe 'SELECT @@collation_server')" "utf8mb4_unicode_ci"
  assert_eq "mariadb max_allowed_packet" \
    "$(docker exec ci-mariadb mariadb -uroot -pci_root_pass -NBe 'SELECT @@max_allowed_packet')" "268435456"
  assert_eq "mariadb performance_schema" \
    "$(docker exec ci-mariadb mariadb -uroot -pci_root_pass -NBe 'SELECT @@performance_schema')" "0"
  assert_eq "mariadb max_connections" \
    "$(docker exec ci-mariadb mariadb -uroot -pci_root_pass -NBe 'SELECT @@max_connections')" "60"
  assert_eq "mariadb skip_name_resolve" \
    "$(docker exec ci-mariadb mariadb -uroot -pci_root_pass -NBe 'SELECT @@skip_name_resolve')" "1"
}

verify_redis() {
  echo "==> Verifying authenticated Redis + maxmemory ($REDIS_IMAGE)"
  docker run -d --name ci-redis-auth \
    -e REDIS_PASSWORD=ci_redis_pass \
    -e REDIS_MAXMEMORY=64mb \
    "$REDIS_IMAGE" >/dev/null

  local deadline=$((SECONDS + 30))
  until docker exec ci-redis-auth redis-cli -a ci_redis_pass --no-auth-warning ping 2>/dev/null | grep -qxF PONG; do
    if [ "$SECONDS" -ge "$deadline" ]; then
      echo "FAIL: authenticated Redis did not become ready" >&2
      exit 1
    fi
    sleep 1
  done

  assert_eq "redis-auth runs as redis uid" \
    "$(docker exec ci-redis-auth awk '/^Uid:/ {print $2}' /proc/1/status)" \
    "$(docker exec ci-redis-auth id -u redis)"
  assert_eq "redis-auth maxmemory" \
    "$(docker exec ci-redis-auth redis-cli --raw -a ci_redis_pass --no-auth-warning CONFIG GET maxmemory | sed -n '2p')" \
    "67108864"
  assert_eq "redis-auth maxmemory-policy" \
    "$(docker exec ci-redis-auth redis-cli --raw -a ci_redis_pass --no-auth-warning CONFIG GET maxmemory-policy | sed -n '2p')" \
    "noeviction"
  assert_eq "redis-auth appendonly" \
    "$(docker exec ci-redis-auth redis-cli --raw -a ci_redis_pass --no-auth-warning CONFIG GET appendonly | sed -n '2p')" \
    "yes"
  assert_eq "redis-auth save" \
    "$(docker exec ci-redis-auth redis-cli --raw -a ci_redis_pass --no-auth-warning CONFIG GET save | sed -n '2p')" \
    ""
  docker stop -t 10 ci-redis-auth >/dev/null
  docker rm -f ci-redis-auth >/dev/null

  echo "==> Starting default Redis for Frappe stack"
  docker run -d --name ci-redis --network "$NETWORK" \
    -v "$VOL_REDIS:/var/lib/redis" \
    "$REDIS_IMAGE" >/dev/null

  deadline=$((SECONDS + 30))
  until docker exec ci-redis redis-cli ping 2>/dev/null | grep -qxF PONG; do
    if [ "$SECONDS" -ge "$deadline" ]; then
      echo "FAIL: default Redis did not become ready" >&2
      exit 1
    fi
    sleep 1
  done

  assert_eq "redis runs as redis uid" \
    "$(docker exec ci-redis awk '/^Uid:/ {print $2}' /proc/1/status)" \
    "$(docker exec ci-redis id -u redis)"
  assert_eq "redis protected-mode" \
    "$(docker exec ci-redis redis-cli --raw CONFIG GET protected-mode | sed -n '2p')" "no"
  assert_eq "redis hz" \
    "$(docker exec ci-redis redis-cli --raw CONFIG GET hz | sed -n '2p')" "5"
  assert_eq "redis maxclients" \
    "$(docker exec ci-redis redis-cli --raw CONFIG GET maxclients | sed -n '2p')" "256"
}

verify_frappe_runtime() {
  echo "==> Verifying Frappe runtime config, processes, and endpoints"
  docker exec ci-frappe python3 - <<'PY'
import json
from pathlib import Path

common = json.loads(Path("/home/frappe/frappe-bench/sites/common_site_config.json").read_text())
assert common["redis_cache"] == "redis://ci-redis:6379/0", common["redis_cache"]
assert common["redis_queue"] == "redis://ci-redis:6379/1", common["redis_queue"]
assert common["redis_socketio"] == "redis://ci-redis:6379/1", common["redis_socketio"]
assert common["default_site"] == "frontend", common["default_site"]
assert common["client_cache_max_bytes"] == 33554432, common["client_cache_max_bytes"]
assert common.get("chromium_path") and Path(common["chromium_path"]).exists(), common.get("chromium_path")
assert not Path("/home/frappe/frappe-bench/sites/currentsite.txt").exists(), "deprecated currentsite.txt exists"

site = json.loads(Path("/home/frappe/frappe-bench/sites/frontend/site_config.json").read_text())
assert site["host_name"] == "https://ci.example.com", site.get("host_name")

assets_link = Path("/home/frappe/frappe-bench/sites/assets")
assert assets_link.is_symlink() and str(assets_link.readlink()) == "/home/frappe/frappe-bench/assets"

procs = []
for p in Path("/proc").iterdir():
    if not p.name.isdigit():
        continue
    try:
        raw_cmd = (p / "cmdline").read_bytes()
        raw_env = (p / "environ").read_bytes()
    except OSError:
        continue
    if raw_cmd:
        cmd = raw_cmd.replace(b"\x00", b" ").decode("utf-8", "replace").strip()
        env = dict(
            item.decode("utf-8", "replace").split("=", 1)
            for item in raw_env.split(b"\x00")
            if b"=" in item
        )
        procs.append((cmd, env))

cmdlines = [cmd for cmd, _ in procs]
nginx_workers = [c for c in cmdlines if c.startswith("nginx: worker process")]
assert len(nginx_workers) == 1, f"expected 1 nginx worker, got {len(nginx_workers)}: {nginx_workers}"

gunicorn_procs = [(c, e) for c, e in procs if "gunicorn" in c and "--workers=1" in c and "--threads=4" in c]
assert gunicorn_procs, "gunicorn with --workers=1 --threads=4 not found"
assert any(
    "--max-requests 1000" in e.get("GUNICORN_CMD_ARGS", "") and e.get("MALLOC_ARENA_MAX") == "2"
    for _, e in gunicorn_procs
), "gunicorn missing GUNICORN_CMD_ARGS or MALLOC_ARENA_MAX=2"

assert any("--max-old-space-size=128" in c and "socketio.js" in c for c in cmdlines), "capped socketio node process not found"
assert any("frappe.utils.bench_helper frappe worker --queue short,default,long" in c for c in cmdlines), "default worker not found"
assert not any("--queue long,default,short" in c for c in cmdlines), "worker-long should be disabled by default"
assert any("frappe.utils.bench_helper frappe schedule" in c for c in cmdlines), "scheduler not found"
print("OK   [frappe runtime assertions passed]")
PY

  local login_status
  login_status="$(curl -sS -o /dev/null -w '%{http_code}' http://127.0.0.1:8080/login)"
  assert_eq "GET /login HTTP status" "$login_status" "200"
}

verify_frappe() {
  echo "==> Starting Frappe ($FRAPPE_IMAGE) on fresh volumes (new-site path)"
  docker run -d --name ci-frappe --network "$NETWORK" \
    -p 127.0.0.1:8080:8080 \
    -v "$VOL_SITES:/home/frappe/frappe-bench/sites" \
    -v "$VOL_LOGS:/home/frappe/frappe-bench/logs" \
    -e DB_HOST=ci-mariadb \
    -e DB_PORT=3306 \
    -e DB_ROOT_PASSWORD=ci_root_pass \
    -e REDIS_URL=redis://ci-redis:6379 \
    -e ADMIN_PASSWORD=ci_admin_pass \
    -e SITE_NAME=frontend \
    -e RAILWAY_PUBLIC_DOMAIN=ci.example.com \
    "$FRAPPE_IMAGE" >/dev/null

  wait_for_frappe_ping 360
  verify_frappe_runtime

  echo "==> Restarting Frappe against existing volumes (graceful shutdown + migrate path)"
  docker restart -t 30 ci-frappe >/dev/null
  wait_for_frappe_ping 180
  verify_frappe_runtime
}

docker network create "$NETWORK" >/dev/null
verify_mariadb
verify_redis
verify_frappe

failed=0
echo "==> All smoke tests passed!"

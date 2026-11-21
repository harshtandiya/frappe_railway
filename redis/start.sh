#!/bin/sh
set -eu
mkdir -p /var/lib/redis/data
chown -R redis:redis /var/lib/redis
# hz 1 (Redis default 10) cuts idle CPU about 9x; Frappe needs no fast key-expiry sweeps.
# maxmemory 0 means no cap. Frappe shares this instance for cache and job queue,
# so a cap with an allkeys-* policy can evict queued jobs; prefer a volatile-* or noeviction policy then.
exec redis-server --dir /var/lib/redis/data \
  --appendonly "${REDIS_APPENDONLY:-yes}" \
  --save "${REDIS_SAVE:-}" \
  --maxmemory "${REDIS_MAXMEMORY:-0}" \
  --maxmemory-policy "${REDIS_MAXMEMORY_POLICY:-allkeys-lru}" \
  --hz "${REDIS_HZ:-1}"

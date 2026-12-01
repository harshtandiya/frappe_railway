#!/bin/sh
set -eu

DATA_DIR="/var/lib/redis/data"
mkdir -p "$DATA_DIR"
find /var/lib/redis ! -user redis -exec chown redis:redis {} +

# Default to noeviction because this instance serves both cache and RQ queues;
# allkeys-lru would silently evict queued jobs and scheduler locks under pressure.
MAXMEMORY_POLICY="${REDIS_MAXMEMORY_POLICY:-noeviction}"

# Disable RDB snapshots when AOF is on (Redis 8 uses a compact RDB preamble in AOF),
# avoiding periodic fork() RSS spikes and extra disk/CPU work.
set -- redis-server \
  --dir "$DATA_DIR" \
  --save "" \
  --appendonly yes \
  --auto-aof-rewrite-min-size 16mb \
  --maxmemory-policy "$MAXMEMORY_POLICY" \
  --maxclients 256 \
  --hz 5 \
  --lazyfree-lazy-expire yes \
  --lazyfree-lazy-server-del yes

if [ -n "${REDIS_MAXMEMORY:-}" ]; then
  set -- "$@" --maxmemory "$REDIS_MAXMEMORY"
fi

if [ -n "${REDIS_PASSWORD:-}" ]; then
  set -- "$@" --requirepass "$REDIS_PASSWORD"
else
  # Private Railway network only; explicitly disable protected mode when unauthenticated.
  set -- "$@" --protected-mode no
fi

exec setpriv --reuid=redis --regid=redis --clear-groups -- "$@"

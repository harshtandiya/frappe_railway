# Configuration & Tuning Reference

Every service in this template ships with lean defaults tuned for Railway's pay-per-second RAM and vCPU billing without hurting responsiveness for solo or small-team usage. All knobs below can be overridden in Railway's **Variables** tab (or **Start Command** for MariaDB) without editing the repository.

---

## Quick scaling recipes

| Profile | Suggested overrides |
| --- | --- |
| **Default (solo / small team, lowest cost)** | No overrides needed (`1` Gunicorn worker × `4` threads, `1` prioritized RQ worker, `128M` InnoDB buffer pool) |
| **Active ERPNext / HRMS team (10–30 users)** | `GUNICORN_WORKERS=2`, `ENABLE_LONG_WORKER=true`, `CLIENT_CACHE_MAX_BYTES=67108864` (64 MB), MariaDB start command `mariadbd --innodb-buffer-pool-size=256M` |
| **Heavy imports / reports / large files** | `ENABLE_LONG_WORKER=true`, `GUNICORN_TIMEOUT=300`, `PROXY_READ_TIMEOUT=300`, `CLIENT_MAX_BODY_SIZE=100m`, MariaDB start command `mariadbd --innodb-buffer-pool-size=512M --max-connections=120` |

---

## `frappe` service

### Required runtime variables

| Variable | What it does | Impact on app |
| --- | --- | --- |
| `DB_HOST` | MariaDB hostname (e.g. `mariadb.railway.internal`). | Entrypoint waits up to 180s for TCP connectivity here before booting or migrating. |
| `DB_ROOT_PASSWORD` | MariaDB `root` password. | Used once on first boot by `bench new-site` to create the site database and user. |
| `REDIS_URL` | Base Redis connection URL (supports auth and query params, e.g. `redis://default:pass@redis.railway.internal:6379`). | Automatically splits cache onto DB `/0` and queues/Socket.IO onto DB `/1` unless a DB index is already in the URL. |
| `ADMIN_PASSWORD` | Initial `Administrator` user password. | Applied only when creating a new site on first boot; changing it later does not reset an existing site's password. |

### Performance, concurrency & memory tuning

| Variable | Default | What it does | How changing it affects the app |
| --- | --- | --- | --- |
| `GUNICORN_WORKERS` | `1` | Number of Gunicorn worker processes handling Python web/API requests (with `--preload` Copy-on-Write). | **Higher** (`2`–`4`): better parallel CPU throughput under heavy concurrent users; adds ~150–250 MB RAM per extra worker. **Default `1`** serves 4 concurrent requests via threads while nginx handles static assets. |
| `GUNICORN_THREADS` | `4` | Threads per Gunicorn worker (`gthread` worker class). | **Higher** (`6`–`8`): handles more simultaneous I/O-bound requests (DB/API waits) with minimal extra RAM, though Python's GIL still serializes pure CPU work per worker. **Lower** (`2`): saves a small amount of memory and DB connections, reduces concurrency. |
| `GUNICORN_TIMEOUT` | `120` | Seconds before Gunicorn kills and restarts a silent/hung worker. | **Higher** (`300`): prevents 502 timeouts on very slow synchronous reports or exports (pair with `PROXY_READ_TIMEOUT`). **Lower**: recovers hung workers faster. |
| `GUNICORN_CMD_ARGS` | `--max-requests 1000 --max-requests-jitter 100` | Extra flags passed directly to Gunicorn. Recycles each worker after 1000–1100 requests. | Reclaims fragmented Python heap memory back to the OS so Railway RAM spend stays flat over weeks (~50ms respawn with `--preload`). Set to `""` to disable recycling; lower (e.g. `500`) to reclaim RAM more aggressively after heavy PDF/report workloads. |
| `ENABLE_LONG_WORKER` | `false` | Truthy (`true`, `1`, `yes`) starts a dedicated `worker-long` process on `long,default,short` and narrows the primary `worker` to `short,default`. | **`false` (default)**: runs 1 worker on `short,default,long` (strict priority order), saving ~100–200 MB RAM 24/7; a multi-minute `long` job (large import/backup) will delay `short` jobs until it finishes. **`true`**: keeps emails/notifications instant even during long jobs, at the cost of one extra resident Python worker. |
| `WORKER_QUEUES` | `short,default,long` (or `short,default` if `ENABLE_LONG_WORKER=true`) | Comma-separated RQ queues consumed by the primary `worker` in priority order. | Lets you customize queue ordering or add custom queues defined in site config. Removing a queue without another worker listening on it will leave jobs in that queue unprocessed. |
| `CLIENT_CACHE_MAX_BYTES` | `33554432` (32 MB) | Sets Frappe v16's `client_cache_max_bytes` in `common_site_config.json`, capping in-process DocType/metadata cache per worker. | **Higher** (e.g. `67108864` = 64 MB) or `0` (unbounded): slightly fewer Redis cache fetches on large ERPNext instances with hundreds of active DocTypes, at the cost of higher per-worker RAM. **Lower**: tighter RAM footprint, slightly more Redis cache traffic. |
| `SOCKETIO_MAX_OLD_SPACE_SIZE` | `128` | Passes `--max-old-space-size=<MB>` to Node.js running `socketio.js`. | Prevents V8 from sizing its heap against Railway's large host RAM and letting idle RSS drift to 200+ MB. Raise (`256`) only if you have thousands of simultaneous WebSocket clients and see V8 OOM restarts in `websocket` logs. |
| `MALLOC_ARENA_MAX` | `2` | Limits Linux glibc per-thread memory arenas across all processes in the container. | Keeps multithreaded Python (`gthread`) RSS ~25–40% lower on multi-core Railway hosts. Leave at `2` unless profiling shows allocator lock contention under extreme multi-threaded CPU load (`4` is a safe upper step). |

### Site, proxy & upload settings

| Variable | Default | What it does | How changing it affects the app |
| --- | --- | --- | --- |
| `SITE_NAME` | `frontend` | Site directory name under `sites/` and Frappe's `default_site`. | Only change before first boot (or match an existing volume's site folder). Changing it on an existing volume creates a brand-new empty site. |
| `DB_PORT` | `3306` | MariaDB TCP port. | Change only if connecting to an external database on a non-standard port. |
| `HOST_NAME` | `https://$RAILWAY_PUBLIC_DOMAIN` | Synced into `sites/<site>/site_config.json` as `host_name`. | Controls the base URL generated by background jobs, password reset emails, notifications, and OAuth callbacks (where there is no HTTP request). Automatically tracks Railway's public or custom domain; set explicitly if behind an external proxy/domain like Cloudflare. |
| `FRAPPE_SITE_NAME_HEADER` | `$SITE_NAME` | Sets `X-Frappe-Site-Name` in nginx so every incoming host routes to the single site. | Set to `$host` only if running multi-tenant sites where each domain maps to a matching `sites/<domain>` folder. |
| `TRUST_UPSTREAM_FORWARDED_PROTO` | `on` | Tells nginx (`on` / `off`) to preserve `X-Forwarded-Proto: https` from Railway's TLS-terminating proxy. | Required on Railway so Frappe generates `https://` redirects, secure cookies, and OAuth callbacks. Only turn `off` if exposing nginx directly over plain HTTP with no trusted proxy in front. |
| `FORWARDED_ALLOW_IPS` | `127.0.0.1,::1` | IPs Gunicorn trusts for `X-Forwarded-*` headers (nginx connects over loopback inside the same container). | Leave at `127.0.0.1,::1` unless proxying to Gunicorn from outside the container. |
| `PORT` / `NGINX_LISTEN_PORT` | `8080` | Port nginx listens on (`NGINX_LISTEN_PORT` defaults to `$PORT`, then `8080`). | Railway injects `PORT` automatically when configured; changing it must match Railway's service target port. |
| `CLIENT_MAX_BODY_SIZE` | `50m` | Maximum HTTP request / file upload size accepted by nginx. | Raise (e.g. `100m` or `250m`) if users upload large PDFs, backups, or data imports and hit HTTP `413 Request Entity Too Large`. |
| `PROXY_READ_TIMEOUT` | `120` | Seconds nginx waits for Gunicorn to respond before returning `504 Gateway Timeout`. | Match or slightly exceed `GUNICORN_TIMEOUT` if you run slow synchronous reports/exports. |
| `NGINX_WORKER_SHUTDOWN_TIMEOUT` | `8s` | Bounds how long nginx waits for open WebSocket/HTTP connections during `SIGQUIT` graceful shutdown. | Keeps container shutdown well inside Supervisor's `15s` / Railway's `30s` drain window; raise slightly if long downloads are cut off during deploys. |
| `UPSTREAM_REAL_IP_ADDRESS` | `127.0.0.1` | Trusted proxy IP/CIDR for nginx `set_real_ip_from`. | Set to your upstream proxy CIDR if you need real client IPs in nginx logs and Frappe rate limiting (pair with `UPSTREAM_REAL_IP_HEADER` and `UPSTREAM_REAL_IP_RECURSIVE=on`). |
| `UPSTREAM_REAL_IP_HEADER` | `X-Forwarded-For` | Header nginx reads the client IP from. | Change only if your edge proxy uses a custom header (e.g. `CF-Connecting-IP`). |
| `UPSTREAM_REAL_IP_RECURSIVE` | `off` | Enables recursive `real_ip` resolution across multiple proxies (`on` / `off`). | Turn `on` if chained behind multiple proxies (e.g. Cloudflare -> Railway -> nginx). |
| `BACKEND` / `SOCKETIO` | `127.0.0.1:8000` / `127.0.0.1:9000` | Internal nginx upstream targets for Gunicorn and Socket.IO. | Normally left untouched in this single-container layout. |

### Redis splitting & custom apps

| Variable | Default | What it does | How changing it affects the app |
| --- | --- | --- | --- |
| `REDIS_CACHE_URL` | `${REDIS_URL}/0` | Overrides Frappe's `redis_cache` URL. | Point to a dedicated Redis service (with `allkeys-lru` and a `maxmemory` cap) if you want strict physical separation between cache and job queues at larger scale. |
| `REDIS_QUEUE_URL` | `${REDIS_URL}/1` | Overrides Frappe's `redis_queue` and `redis_socketio` URLs. | Point to a dedicated persistent `noeviction` Redis instance for high-throughput background job workloads. |
| `FRAPPE_APPS` *(build arg)* | `""` | Comma-separated `<git-url>[@<branch>]` list cloned and compiled into the Docker image (branch defaults to `version-16`). | Adding apps requires a rebuild. Bundled `erpnext` reuses the base image's pinned `v16.34.1` copy without cloning or rebuilding assets; external apps trigger `bench build` and add their Python + asset footprint to image size and runtime RAM. |

---

## `mariadb` service

MariaDB settings live in [mariadb/frappe.cnf](file:///Users/harsh/dev/frappe_on_railway/frappe_railway/mariadb/frappe.cnf) and [mariadb/Dockerfile](file:///Users/harsh/dev/frappe_on_railway/frappe_railway/mariadb/Dockerfile). You can override any server flag in Railway without rebuilding by setting a **Start Command** such as `mariadbd --innodb-buffer-pool-size=256M --max-connections=100`.

| Setting | Default | What it does | How changing it affects the app |
| --- | --- | --- | --- |
| `innodb_buffer_pool_size` | `128M` | In-memory cache for InnoDB tables and indexes (the main DB performance lever). | **Higher** (`256M`–`1G`): faster Desk queries and reports on large databases; directly increases MariaDB RSS on Railway. **Lower** (`64M`): saves ~64 MB RAM on tiny vanilla sites, but increases disk I/O on ERPNext. |
| `aria_pagecache_buffer_size` | `16M` | Cache for MariaDB's internal Aria engine (used for system/temp tables; upstream default is `128M`). | Lowered from `128M` to save ~112 MB RAM since Frappe tables use InnoDB. Raise (`32M`–`64M`) only if complex `GROUP BY` reports spill heavily to disk temp tables. |
| `key_buffer_size` | `8M` | Legacy MyISAM index cache (upstream default is `128M`). | Frappe does not use MyISAM; keeping this at `8M` saves ~120 MB RAM with zero UX impact. |
| `innodb_log_buffer_size` | `8M` | Buffer for uncommitted InnoDB redo log writes (upstream default `16M`). | Sufficient for single-site Frappe; raise to `16M`–`32M` only under very heavy bulk write/import workloads. |
| `performance_schema` | `OFF` | Disables MariaDB's detailed runtime instrumentation tables. | Saves ~100–200 MB RAM and CPU overhead. Only enable (`ON`) temporarily when actively profiling DB lock/query internals. |
| `innodb_snapshot_isolation` | `OFF` | Disables MariaDB 11.8's stricter snapshot write-conflict check (required by `frappe_docker` for Frappe). | **Keep `OFF`** on MariaDB 11.8 — turning it `ON` causes Frappe Error 1020 concurrency failures in background jobs. |
| `max_connections` | `60` | Maximum concurrent client connections (upstream default `151`). | Plenty for 1–2 Gunicorn workers × 4 threads + workers + scheduler (~10–20 active). Raise (`100`–`150`) if you scale `GUNICORN_WORKERS` or run multiple external scripts and see `Too many connections`. |
| `table_open_cache` / `table_definition_cache` | `400` / `400` | Number of open table descriptors and cached table definitions (upstream default `2000`). | Cuts idle DB metadata memory. Raise (`800`–`1200`) on large multi-app installs (ERPNext + HRMS + LMS) if `Opened_tables` grows rapidly. |
| `tmp_table_size` / `max_heap_table_size` | `32M` / `32M` | Maximum size of in-memory internal temporary tables before spilling to disk. | Bounds single-query RAM spikes. Raise (`64M`) if heavy financial/stock reports frequently spill to disk. |
| `max_allowed_packet` | `256M` | Maximum single SQL packet/query size (upstream default `16M`). | Prevents failures when restoring `.sql` backups, importing large fixtures, or storing large payloads. |
| `wait_timeout` / `interactive_timeout` | `600` | Seconds before MariaDB closes an idle connection. | Prevents `MySQL server has gone away` during long migrations or jobs while still reaping abandoned connections. |
| `skip_name_resolve` | `ON` | Skips reverse DNS lookups on incoming connections. | Faster connects over Railway's IPv6 private network (compatible with `bench new-site`'s `%` host scope). |
| `MALLOC_ARENA_MAX` *(env)* | `2` | Caps glibc malloc arenas in `mariadbd`. | Keeps MariaDB RSS lower over long uptimes. |

---

## `redis` service

Configured via [redis/start.sh](file:///Users/harsh/dev/frappe_on_railway/frappe_railway/redis/start.sh).

### Runtime variables

| Variable | Default | What it does | How changing it affects the app |
| --- | --- | --- | --- |
| `REDIS_PASSWORD` | `""` | Passes `--requirepass` to `redis-server` and keeps Redis protected mode enabled. | Enables authentication on Redis. When set, update `frappe`'s `REDIS_URL` to include the password (`redis://default:<password>@redis.railway.internal:6379`). |
| `REDIS_MAXMEMORY` | `""` (unlimited) | Passes `--maxmemory <size>` (e.g. `128mb`, `256mb`) to cap Redis RAM usage. | Hard-caps Redis memory on Railway. Because `REDIS_MAXMEMORY_POLICY` defaults to `noeviction`, hitting the cap causes write errors instead of silently losing RQ jobs — size it above your active cache + queue footprint (usually `128mb`–`256mb` is plenty). |
| `REDIS_MAXMEMORY_POLICY` | `noeviction` | Eviction strategy when `REDIS_MAXMEMORY` is reached. | **Keep `noeviction`** when sharing one Redis instance for both cache and RQ queues. Only switch to `allkeys-lru` if this service is used exclusively as `REDIS_CACHE_URL` with a separate Redis for `REDIS_QUEUE_URL`. |

### Baked optimizations in `redis/start.sh`

| Flag | Value | What it does & impact |
| --- | --- | --- |
| `--save ""` + `--appendonly yes` | AOF-only | Disables redundant RDB background snapshots (Redis 8 already writes a compact RDB preamble inside AOF rewrites), avoiding periodic `fork()` Copy-on-Write RAM spikes and extra CPU/disk I/O. |
| `--auto-aof-rewrite-min-size` | `16mb` | Compacts the AOF log earlier than Redis's `64mb` default, keeping Railway volume usage smaller and cold restarts faster. |
| `--hz` | `5` | Halves idle background cron wakeups (down from `10`), lowering idle Railway vCPU usage; Redis's built-in `dynamic-hz` automatically scales back up under load. |
| `--maxclients` | `256` | Tighter client cap than Redis's `10000` default, appropriate for a Frappe stack. |
| `--lazyfree-lazy-expire yes` / `--lazyfree-lazy-server-del yes` | Enabled | Frees large expired or deleted cache keys on a background thread so `bench clear-cache` and TTL expirations don't stall Redis. |

---

## Railway deploy settings

Configured in [frappe/railway.json](file:///Users/harsh/dev/frappe_on_railway/frappe_railway/frappe/railway.json), [mariadb/railway.json](file:///Users/harsh/dev/frappe_on_railway/frappe_railway/mariadb/railway.json), and [redis/railway.json](file:///Users/harsh/dev/frappe_on_railway/frappe_railway/redis/railway.json):

- `drainingSeconds: 30` on all three services gives Supervisor (`stopwaitsecs=25`), MariaDB (InnoDB flush), and Redis (AOF flush) enough time to shut down cleanly on redeploy before `SIGKILL`.
- `healthcheckPath: "/api/method/ping"` with `healthcheckTimeout: 600` on `frappe` accommodates first-boot site creation and migrations.
- `restartPolicyType: "ON_FAILURE"` (`10` retries) pairs with [frappe/supervisor-fatal-exit.py](file:///Users/harsh/dev/frappe_on_railway/frappe_railway/frappe/supervisor-fatal-exit.py) so Railway restarts the container if any critical Frappe process permanently fails.
- App Sleeping (`sleepApplication`) is intentionally disabled: Frappe's background worker and scheduler keep private network connections active to Redis/MariaDB, and cold-booting Frappe on HTTP requests would add 10–25s of latency.

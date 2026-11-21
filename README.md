# Frappe on Railway

A Railway-compatible deployment of [Frappe Framework](https://github.com/frappe/frappe), pinned to the Frappe `v16` line via the `frappe/erpnext:v16.34.1` base image.

[![Deploy on Railway](https://railway.com/button.svg)](https://railway.com/deploy/frappe-framework?referralCode=yvOvkY&utm_medium=integration&utm_source=button&utm_campaign=frappe-framework)

Railway does not support sharing one volume across independent services. Frappe's production topology shares `sites` between backend, frontend, WebSocket, workers, and scheduler, so this template runs those application processes under Supervisor in one container while keeping MariaDB and Redis as separate private services.

## Services

- `frappe`: Frappe backend, nginx frontend, Socket.IO, short and long workers, scheduler
- `mariadb`: persistent MariaDB 11.8.8
- `redis`: persistent Redis queue/cache

The first deployment creates the `frontend` site as vanilla Frappe. Later deployments run `bench migrate` automatically. A plain restart of the same image skips `migrate`, so it boots in seconds.

## Installing apps

Sites are created with Frappe only. To add applications, set the `FRAPPE_APPS` environment variable at build time as a comma-separated list of `<git-url>@<branch>` entries, for example:

```
FRAPPE_APPS=https://github.com/frappe/erpnext@version-16,https://github.com/frappe/hrms@version-16
```

On boot the template installs any app from that list that is not already installed on the site, and runs `bench migrate` on every subsequent boot. ERPNext ships in the base image, so listing it reuses the pinned `v16.34.1` copy instead of cloning the branch. Use public HTTPS URLs; the build has no Git credentials.

> Railway config-as-code reads `FRAPPE_APPS` from the service's build variables. Changing it requires a rebuild, because application assets are compiled into the image.

## Updating

Update and test the base image and the apps in `FRAPPE_APPS` together. Frappe application versions must remain compatible.

## Tuning resources

The defaults are sized for a small site with low traffic. Each setting is an environment variable on the Railway service, so you can change it without forking the template. Changes take effect on the next deploy or restart.

Measured idle (Docker, after login and a few page loads, then 3 minutes of no traffic):

| Setup | Memory | Idle CPU |
| --- | --- | --- |
| Previous template | 528 MB (frappe 376, MariaDB 146, Redis 6) | ~300 ms/min |
| Current defaults | 389 MB (frappe 274, MariaDB 110, Redis 5) | ~100 ms/min |
| Lite mode (one service) | 288 MB | ~105 ms/min |

### `frappe` service

| Variable | Default | Effect |
| --- | --- | --- |
| `GUNICORN_WORKERS` | `1` | Web worker processes. Each adds about 70–130 MB. Raise it for more concurrent traffic. |
| `GUNICORN_THREADS` | `4` | Threads per web worker. |
| `GUNICORN_TIMEOUT` | `120` | Request timeout, in seconds. |
| `GUNICORN_PRELOAD` | `auto` | `auto` preloads the app only with 2 or more workers, so they share memory. With 1 worker, preload only duplicates the app in the master (about 25 MB). |
| `GUNICORN_MAX_REQUESTS` / `GUNICORN_MAX_REQUESTS_JITTER` | `5000` / `500` | Restart a web worker after this many requests to bound memory growth. `0` disables it. |
| `WORKER_QUEUES` | `short,default,long` | Background workers. Separate groups with `;` to run one worker per group, for example `short,default;long,default,short` (the previous template's two workers). Each worker is about 50 MB. |
| `ENABLE_SCHEDULER` | `1` | `0` removes the scheduler process (about 50 MB). Scheduled jobs (emails, reports, cleanups) then do not run. |
| `SCHEDULER_TICK_INTERVAL` | Frappe's default (240) | Seconds between scheduler runs. |
| `ENABLE_SOCKETIO` | `1` | `0` removes the Node.js realtime server (about 40–65 MB). The desk then has no live updates or progress bars, and the browser logs failed socket reconnects. |
| `NGINX_WORKER_PROCESSES` | `1` | nginx's default, `auto`, starts one worker per host CPU, and Railway hosts can have many. |
| `MALLOC_ARENA_MAX` | `2` | Limits glibc malloc arenas in threaded Python processes. |
| `MIGRATE_ON_BOOT` | `auto` | `auto` runs `bench migrate` only when the image changed since the last migrate. `always` runs it on every boot, as the previous template did. `never` never runs it. |
| `DB_TYPE` | `mariadb` | `sqlite` creates the site on SQLite. It only applies when the site is first created. |
| `EMBEDDED_REDIS` | `auto` | `on` runs Redis inside this container. `auto` turns it on when `REDIS_URL` is unset. |
| `EMBEDDED_REDIS_PERSIST` | `0` | `1` stores the embedded Redis data on the `sites` volume. Without it, queued jobs and cache are lost on restart. |
| `REDIS_MAXMEMORY`, `REDIS_MAXMEMORY_POLICY`, `REDIS_HZ` | `0`, `allkeys-lru`, `1` | Embedded Redis settings. They work the same as on the `redis` service. |

### `mariadb` service

| Variable | Default | Effect |
| --- | --- | --- |
| `MARIADB_INNODB_BUFFER_POOL_SIZE` | `128M` | The main data cache. Raise it as the database grows; `64M` is enough for a new site. |
| `MARIADB_MAX_CONNECTIONS` | `50` | MariaDB's default is 151. |
| `MARIADB_KEY_BUFFER_SIZE` | `8M` | MyISAM cache. Frappe uses InnoDB. |
| `MARIADB_ARIA_PAGECACHE_BUFFER_SIZE` | `16M` | Aria cache, used for internal temporary tables. |
| `MARIADB_INNODB_LOG_BUFFER_SIZE` | `8M` | |
| `MARIADB_TMP_TABLE_SIZE` | `16M` | In-memory temporary table limit. |
| `MARIADB_THREAD_CACHE_SIZE` | `8` | |
| `MARIADB_PERFORMANCE_SCHEMA` | `OFF` | |
| `MARIADB_EXTRA_CONFIG` | empty | Extra lines appended to the `[mariadbd]` section, for example `innodb_flush_log_at_trx_commit = 2`. |

### `redis` service

| Variable | Default | Effect |
| --- | --- | --- |
| `REDIS_HZ` | `1` | Redis's default of 10 uses about 9 times more CPU when idle. |
| `REDIS_APPENDONLY` | `yes` | Keeps queued jobs across restarts. |
| `REDIS_SAVE` | empty | RDB snapshot schedule. It is off because AOF already persists the data. |
| `REDIS_MAXMEMORY` | `0` | No cap. Frappe keeps its cache and job queue in this one instance, so with a cap and an `allkeys-*` policy Redis can evict queued jobs. Use `volatile-lru` or `noeviction` if you set a cap. |
| `REDIS_MAXMEMORY_POLICY` | `allkeys-lru` | |

## Lite mode: one service with SQLite

For development, demos or a personal site, you can run everything in the `frappe` service:

1. Before the first deploy, set `DB_TYPE=sqlite` on the `frappe` service and remove `DB_HOST`, `DB_ROOT_PASSWORD` and `REDIS_URL`.
2. Delete the `mariadb` and `redis` services.

The database is a file in the `sites` volume, so the volume's backups cover it. Redis runs inside the container. With nothing on the private network, the service sends no traffic while idle, so Railway's [Serverless](https://docs.railway.com/reference/app-sleeping) setting can put it to sleep. A restart boots in about 6 seconds.

Limits:

- Frappe calls its SQLite support experimental.
- SQLite allows one writer at a time. Concurrent writes wait for up to 5 seconds and then fail with `database is locked`.
- Many apps use MariaDB-specific SQL. ERPNext and HRMS do not support SQLite.
- You cannot switch an existing site between MariaDB and SQLite by changing `DB_TYPE`. Create a new site and move the data with a backup and restore.


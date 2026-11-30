# Frappe on Railway

A Railway-compatible deployment of [Frappe Framework](https://github.com/frappe/frappe), pinned to the Frappe `v16` line via the `frappe/erpnext:v16.34.1` base image.

[![Deploy on Railway](https://railway.com/button.svg)](https://railway.com/deploy/frappe-framework?referralCode=yvOvkY&utm_medium=integration&utm_source=button&utm_campaign=frappe-framework)

Railway does not support sharing one volume across independent services. Frappe's production topology shares `sites` between backend, frontend, WebSocket, workers, and scheduler, so this template runs those application processes under Supervisor in one container while keeping MariaDB and Redis as separate private services.

## Services

- `frappe`: Frappe backend, nginx frontend, Socket.IO, short and long workers, scheduler (with fatal-exit supervision so Railway restarts unhealthy containers)
- `mariadb`: persistent MariaDB 11.8.8 configured for Frappe (`utf8mb4`, `256M` packet limit)
- `redis`: persistent Redis 8.2.8 running unprivileged with AOF enabled and `noeviction` so RQ jobs are never evicted (Frappe isolates cache on DB `0` and queues/Socket.IO on DB `1`)

The first deployment creates the `frontend` site as vanilla Frappe. Later deployments run `bench migrate` automatically.

## Environment variables

### `frappe`

| Variable | Required | Default | Description |
| --- | --- | --- | --- |
| `DB_HOST` | Yes | — | MariaDB host (e.g. `mariadb.railway.internal`) |
| `DB_ROOT_PASSWORD` | Yes | — | MariaDB root password for initial site creation |
| `REDIS_URL` | Yes | — | Redis URL (used for cache on DB `0` and queues on DB `1` unless a DB index is specified) |
| `ADMIN_PASSWORD` | Yes | — | Initial `Administrator` password |
| `SITE_NAME` | No | `frontend` | Site directory name |
| `DB_PORT` | No | `3306` | MariaDB port |
| `REDIS_CACHE_URL` | No | `${REDIS_URL}/0` | Override URL for Frappe cache |
| `REDIS_QUEUE_URL` | No | `${REDIS_URL}/1` | Override URL for RQ queues and Socket.IO |
| `HOST_NAME` | No | `https://$RAILWAY_PUBLIC_DOMAIN` | Public site URL used by background jobs and emails |
| `FRAPPE_SITE_NAME_HEADER` | No | `$SITE_NAME` | Site header passed by nginx |
| `FRAPPE_APPS` | No (build arg) | `""` | Comma-separated `<git-url>[@<branch>]` apps to bake into the image |

### `redis`

| Variable | Required | Default | Description |
| --- | --- | --- | --- |
| `REDIS_PASSWORD` | No | `""` | Enables Redis authentication (`requirepass`) when set |
| `REDIS_MAXMEMORY` | No | `""` | Optional memory cap passed to `--maxmemory` |
| `REDIS_MAXMEMORY_POLICY` | No | `noeviction` | Eviction policy (keep `noeviction` when sharing Redis with RQ queues) |

## Installing apps

Sites are created with Frappe only. To add applications, set the `FRAPPE_APPS` environment variable at build time as a comma-separated list of `<git-url>[@<branch>]` entries, for example:

```
FRAPPE_APPS=https://github.com/frappe/erpnext@version-16,https://github.com/frappe/hrms@version-16
```

On boot the template installs any app from that list that is not already installed on the site, and runs `bench migrate` on every subsequent boot. ERPNext ships in the base image, so listing it reuses the pinned `v16.34.1` copy without cloning or rebuilding assets. Use public HTTPS URLs; the build has no Git credentials.

> Railway config-as-code reads `FRAPPE_APPS` from the service's build variables. Changing it requires a rebuild, because application assets are compiled into the image.

## Updating

Update and test the base image and the apps in `FRAPPE_APPS` together. Frappe application versions must remain compatible.

# Frappe on Railway

A Railway-compatible deployment of [Frappe Framework](https://github.com/frappe/frappe), pinned to the Frappe `v16` line via the `frappe/erpnext:v16.34.1` base image.

[![Deploy on Railway](https://railway.com/button.svg)](https://railway.com/deploy/frappe-framework?referralCode=yvOvkY&utm_medium=integration&utm_source=button&utm_campaign=frappe-framework)

Railway does not support sharing one volume across independent services. Frappe's production topology shares `sites` between backend, frontend, WebSocket, workers, and scheduler, so this template runs those application processes under Supervisor in one container while keeping MariaDB and Redis as separate private services.

## Services

- `frappe`: Frappe backend (Gunicorn `gthread` with `--preload`), nginx (`1` worker), Socket.IO (capped V8 heap), prioritized RQ worker (`short,default,long` by default, optional dedicated `worker-long`), and scheduler — invoking `bench_helper` directly without idle `bench` wrapper processes, with fatal-exit supervision so Railway restarts unhealthy containers
- `mariadb`: persistent MariaDB 11.8.8 tuned for Frappe (`utf8mb4`, `innodb_snapshot_isolation=OFF`, `128M` InnoDB buffer pool, trimmed Aria/MyISAM buffers, `performance_schema=OFF`, `256M` packet limit)
- `redis`: persistent Redis 8.2.8 running unprivileged with AOF-only persistence (`save ""`), `16mb` AOF rewrite threshold, `hz 5`, and `noeviction` so RQ jobs are never evicted (Frappe isolates cache on DB `0` and queues/Socket.IO on DB `1`)

The first deployment creates the `frontend` site as vanilla Frappe. Later deployments run `bench migrate` automatically.

## Configuration & tuning

Defaults are tuned to minimize Railway RAM and vCPU spend for solo and small-team deployments while keeping UI and background jobs responsive.

See [CONFIGURATION.md](./CONFIGURATION.md) for the complete list of all toggleable and customizable settings across `frappe`, `mariadb`, and `redis` — including what each setting does, how changing it affects the app and cost, and scaling recipes.

## Installing apps

Sites are created with Frappe only. To add applications, set the `FRAPPE_APPS` environment variable at build time as a comma-separated list of `<git-url>[@<branch>]` entries, for example:

```
FRAPPE_APPS=https://github.com/frappe/erpnext@version-16,https://github.com/frappe/hrms@version-16
```

On boot the template installs any app from that list that is not already installed on the site, and runs `bench migrate` on every subsequent boot. ERPNext ships in the base image, so listing it reuses the pinned `v16.34.1` copy without cloning or rebuilding assets. Use public HTTPS URLs; the build has no Git credentials.

> Railway config-as-code reads `FRAPPE_APPS` from the service's build variables. Changing it requires a rebuild, because application assets are compiled into the image.

## Updating

Update and test the base image and the apps in `FRAPPE_APPS` together. Frappe application versions must remain compatible.

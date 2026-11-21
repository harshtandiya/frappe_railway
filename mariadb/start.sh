#!/bin/bash
# Renders a small-footprint config from env, then hands off to the image's entrypoint.
# MariaDB's defaults assume a dedicated server; a single Frappe site needs far less.
set -euo pipefail

cat > /etc/mysql/conf.d/zz-frappe.cnf <<CNF
[mariadbd]
character-set-server = utf8mb4
collation-server = utf8mb4_unicode_ci
character-set-client-handshake = OFF
skip-name-resolve
performance_schema = ${MARIADB_PERFORMANCE_SCHEMA:-OFF}
innodb_buffer_pool_size = ${MARIADB_INNODB_BUFFER_POOL_SIZE:-128M}
innodb_log_buffer_size = ${MARIADB_INNODB_LOG_BUFFER_SIZE:-8M}
key_buffer_size = ${MARIADB_KEY_BUFFER_SIZE:-8M}
aria_pagecache_buffer_size = ${MARIADB_ARIA_PAGECACHE_BUFFER_SIZE:-16M}
max_connections = ${MARIADB_MAX_CONNECTIONS:-50}
thread_cache_size = ${MARIADB_THREAD_CACHE_SIZE:-8}
tmp_table_size = ${MARIADB_TMP_TABLE_SIZE:-16M}
max_heap_table_size = ${MARIADB_TMP_TABLE_SIZE:-16M}
${MARIADB_EXTRA_CONFIG:-}
CNF

exec docker-entrypoint.sh mariadbd "$@"

FROM docker.io/frappe/erpnext:v16.60.0@sha256:a64a155445a39b29cc47071f01bc484d489108785178f5691a55c13e9dd98c83

USER root
# hadolint ignore=DL3008
RUN apt-get update \
    && apt-get install -y --no-install-recommends supervisor \
    && rm -rf /var/lib/apt/lists/* \
    # Railway exposes host CPU counts; cap nginx to 1 event-driven worker instead of spawning dozens.
    && sed -i -E 's/^[[:space:]]*worker_processes[[:space:]]+[^;]+;/worker_processes 1;/' /etc/nginx/nginx.conf \
    && grep -Eq '^worker_processes 1;' /etc/nginx/nginx.conf

COPY --chmod=755 build-apps.sh /tmp/build-apps.sh

USER frappe
WORKDIR /home/frappe/frappe-bench
ARG FRAPPE_APPS=""
RUN FRAPPE_APPS="$FRAPPE_APPS" /tmp/build-apps.sh

# Entrypoint fixes fresh Railway volume ownership and launches supervisord (which drops to frappe).
# hadolint ignore=DL3002
USER root
RUN rm -f /tmp/build-apps.sh
COPY --chmod=755 entrypoint.sh /usr/local/bin/frappe-entrypoint
COPY --chmod=755 supervisor-fatal-exit.py /usr/local/bin/supervisor-fatal-exit
COPY supervisord.conf /etc/supervisor/conf.d/frappe.conf

ENV PORT=8080 \
    MALLOC_ARENA_MAX=2
EXPOSE 8080
ENTRYPOINT ["/usr/local/bin/frappe-entrypoint"]

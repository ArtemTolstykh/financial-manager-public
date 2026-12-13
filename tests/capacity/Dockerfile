FROM caddy:2.10.2-alpine AS caddy
FROM fm-p6-capacity-api:local

USER root
RUN apt-get update \
    && apt-get install -y --no-install-recommends postgresql-16 \
    && rm -rf /var/lib/apt/lists/*
COPY --from=caddy /usr/bin/caddy /usr/local/bin/caddy
COPY deploy/caddy/Caddyfile /bench/Caddyfile
COPY deploy/postgres/01-demo.sql /bench/01-demo.sql
COPY --chmod=755 tests/capacity/start.sh /bench/start.sh

ENTRYPOINT ["/bin/bash", "/bench/start.sh"]

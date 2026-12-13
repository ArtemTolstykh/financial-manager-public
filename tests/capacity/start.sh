#!/usr/bin/env bash
set -euo pipefail

pg=/usr/lib/postgresql/16/bin
data=/tmp/benchmark-postgres
socket=/tmp/benchmark-socket
install -d -m 0700 -o postgres -g postgres "$data" "$socket"
install -d -m 0700 -o app -g app /tmp/caddy-data /tmp/caddy-config

runuser -u postgres -- "$pg/initdb" -D "$data" --no-locale --encoding=UTF8 \
    --auth-local=peer --auth-host=scram-sha-256 > /tmp/benchmark-initdb.log
runuser -u postgres -- "$pg/pg_ctl" -D "$data" -l /tmp/benchmark-postgres.log \
    -o "-c listen_addresses='' -c unix_socket_directories=$socket" -w start

api=
caddy=
cleanup() {
    if [ -n "$caddy" ]; then kill "$caddy" 2>/dev/null || true; fi
    if [ -n "$api" ]; then kill "$api" 2>/dev/null || true; fi
    runuser -u postgres -- "$pg/pg_ctl" -D "$data" -m fast -w stop >/dev/null
}
trap cleanup EXIT
trap 'exit 0' TERM INT

chmod 0755 "$socket"
runuser -u postgres -- "$pg/psql" -X -v ON_ERROR_STOP=1 -h "$socket" -d postgres \
    -c 'CREATE ROLE app LOGIN' -c 'CREATE DATABASE financial_manager OWNER app' >/dev/null
runuser -u app -- "$pg/psql" -X -v ON_ERROR_STOP=1 -h "$socket" -d financial_manager \
    -f /bench/01-demo.sql >/tmp/benchmark-schema.log

export Database__Host="$socket" Database__Name=financial_manager Database__Username=app
export ASPNETCORE_ENVIRONMENT=Development ASPNETCORE_URLS=http://127.0.0.1:8080
export Logging__LogLevel__Default=Warning
runuser -u app -- dotnet /app/FinancialManager.Api.dll --apply-identity-schema
runuser -u app -- dotnet /app/FinancialManager.Api.dll --apply-ledger-schema
runuser -u app -- dotnet /app/FinancialManager.Api.dll &
api=$!
XDG_DATA_HOME=/tmp/caddy-data XDG_CONFIG_HOME=/tmp/caddy-config \
    HTTPS_LISTEN_PORT=8443 API_UPSTREAM=127.0.0.1:8080 \
    runuser -u app -- caddy run --config /bench/Caddyfile --adapter caddyfile &
caddy=$!
wait -n "$api" "$caddy"

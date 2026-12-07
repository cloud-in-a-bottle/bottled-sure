#!/bin/bash
# Cloud in a Bottle supervisor for Sure.
#
# Boots, in order:
#   1. Postgres on a unix socket only, cluster on the app's permanent data dir.
#   2. Redis on loopback, data on the app's temp data dir.
#   3. Puma via upstream's bin/docker-entrypoint (which runs db:prepare first) on :8080.
#   4. Sidekiq, once Puma answers /up (so migrations have run).
#
# If any of them exits, the container exits and Cloud in a Bottle restarts it.
set -euo pipefail

log() { echo "[bottle] $*"; }

DATA_DIR="${BOTTLE_APP_DATA_DIR:?BOTTLE_APP_DATA_DIR is not set}"
TEMP_DIR="${BOTTLE_APP_TEMP_DIR:-${DATA_DIR}/tmp}"
PGDATA="${DATA_DIR}/postgres"
PG_SOCKET_DIR="/run/sure-postgres"
PG_DB="sure_production"
PG_USER="sure"
REDIS_DIR="${TEMP_DIR}/redis"
STORAGE_DIR="${DATA_DIR}/storage"
APP_PORT=8080

# setpriv keeps the environment (unlike su/runuser), which the Rails processes need.
as_user() { local u="$1"; shift; setpriv --reuid="$u" --regid="$u" --init-groups env HOME="$(getent passwd "$u" | cut -d: -f6)" "$@"; }
as_postgres() { as_user postgres "$@"; }
as_rails() { as_user rails "$@"; }

mkdir -p "${PGDATA}" "${PG_SOCKET_DIR}" "${REDIS_DIR}" "${STORAGE_DIR}"
chmod 0700 "${PGDATA}"
chown postgres:postgres "${PGDATA}" "${PG_SOCKET_DIR}"
chown redis:redis "${REDIS_DIR}"
chown -R rails:rails "${STORAGE_DIR}"

# --- secrets ---------------------------------------------------------------------------------------------------------
# Generated once and kept on the permanent data dir. Upstream derives the Active Record encryption keys from
# SECRET_KEY_BASE when they are unset, so losing this file makes encrypted columns unreadable: it is part of the
# app's data and is backed up with it.
SECRET_FILE="${DATA_DIR}/secret_key_base"
if [ ! -s "${SECRET_FILE}" ]; then
  log "Generating SECRET_KEY_BASE"
  (umask 077; head -c 64 /dev/urandom | od -An -tx1 | tr -d ' \n' > "${SECRET_FILE}")
fi
chown rails:rails "${SECRET_FILE}"
chmod 0600 "${SECRET_FILE}"
SECRET_KEY_BASE="$(cat "${SECRET_FILE}")"
export SECRET_KEY_BASE

# --- 1. Postgres -----------------------------------------------------------------------------------------------------
if [ ! -s "${PGDATA}/PG_VERSION" ]; then
  log "Initializing Postgres ${PG_MAJOR} cluster"
  as_postgres initdb -D "${PGDATA}" --auth-local=trust --auth-host=reject --encoding=UTF8 --locale=C.UTF-8 >/dev/null
  {
    echo "listen_addresses = ''"
    echo "unix_socket_directories = '${PG_SOCKET_DIR}'"
    echo "shared_buffers = 128MB"
  } >> "${PGDATA}/postgresql.conf"
fi

cluster_major="$(cat "${PGDATA}/PG_VERSION")"
if [ "${cluster_major}" != "${PG_MAJOR}" ]; then
  log "FATAL: the database was created by Postgres ${cluster_major} but this image runs Postgres ${PG_MAJOR}."
  log "Dump it with the old image and restore it into a fresh cluster; see bottle/README.md."
  exit 1
fi

log "Starting Postgres"
as_postgres postgres -D "${PGDATA}" &
PG_PID=$!
for _ in $(seq 1 120); do
  as_postgres pg_isready -q -h "${PG_SOCKET_DIR}" && break
  kill -0 "${PG_PID}" 2>/dev/null || { log "FATAL: Postgres exited during startup"; exit 1; }
  sleep 1
done
as_postgres pg_isready -q -h "${PG_SOCKET_DIR}" || { log "FATAL: Postgres did not become ready"; exit 1; }

as_postgres psql -h "${PG_SOCKET_DIR}" -d postgres -v ON_ERROR_STOP=1 -q <<SQL
SELECT 'CREATE ROLE ${PG_USER} LOGIN CREATEDB' WHERE NOT EXISTS (SELECT FROM pg_roles WHERE rolname = '${PG_USER}')\gexec
SQL

export DB_HOST="${PG_SOCKET_DIR}"
export DB_PORT=5432
export POSTGRES_USER="${PG_USER}"
export POSTGRES_DB="${PG_DB}"
unset POSTGRES_PASSWORD

# --- 2. Redis --------------------------------------------------------------------------------------------------------
log "Starting Redis"
as_user redis redis-server --bind 127.0.0.1 --port 6379 --dir "${REDIS_DIR}" \
  --save 60 1 --appendonly no --protected-mode yes --loglevel warning &
REDIS_PID=$!
export REDIS_URL="redis://127.0.0.1:6379/1"

# --- Rails environment -----------------------------------------------------------------------------------------------
if [ -n "${BOTTLE_APP_NAME:-}" ] && [ -n "${BOTTLE_ZONE_DOMAIN:-}" ]; then
  export APP_DOMAIN="${APP_DOMAIN:-${BOTTLE_APP_NAME}.${BOTTLE_ZONE_DOMAIN}}"
fi
export PORT="${APP_PORT}"
export RAILS_MAX_THREADS="${RAILS_MAX_THREADS:-5}"

# Active Storage's "local" service writes to /rails/storage; keep it on the permanent data dir.
rm -rf /rails/storage
ln -s "${STORAGE_DIR}" /rails/storage

cd /rails

# --- 3. Puma ---------------------------------------------------------------------------------------------------------
# Upstream's entrypoint enables jemalloc and runs db:prepare before exec'ing the server.
log "Preparing the database and starting Puma on :${APP_PORT}"
as_rails ./bin/docker-entrypoint ./bin/rails server &
WEB_PID=$!

# --- 4. Sidekiq ------------------------------------------------------------------------------------------------------
# Wait for Puma (and so for migrations) before starting the worker.
(
  until curl -fsS -o /dev/null "http://127.0.0.1:${APP_PORT}/up"; do
    if ! kill -0 "${WEB_PID}" 2>/dev/null; then exit 1; fi
    sleep 2
  done
  log "Starting Sidekiq"
  exec setpriv --reuid=rails --regid=rails --init-groups env HOME=/home/rails ./bin/docker-entrypoint bundle exec sidekiq
) &
WORKER_PID=$!

terminate() {
  log "Shutting down"
  kill -TERM "${WORKER_PID}" "${WEB_PID}" 2>/dev/null || true
  wait "${WORKER_PID}" "${WEB_PID}" 2>/dev/null || true
  kill -TERM "${REDIS_PID}" 2>/dev/null || true
  # SIGINT is Postgres' "fast" shutdown.
  kill -INT "${PG_PID}" 2>/dev/null || true
  wait "${REDIS_PID}" "${PG_PID}" 2>/dev/null || true
  exit "${1:-0}"
}
trap 'terminate 0' TERM INT

wait -n "${WEB_PID}" "${WORKER_PID}" "${REDIS_PID}" "${PG_PID}" || true
log "A supervised process exited; tearing down"
terminate 1

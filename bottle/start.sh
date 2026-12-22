#!/bin/bash
# Cloud in a Bottle supervisor for Sure.
#
# Boots, in order:
#   1. Postgres on a unix socket only, cluster on the app's permanent data dir.
#   2. Redis on loopback, data on the app's temp data dir.
#   3. Puma via upstream's bin/docker-entrypoint (which runs db:prepare first) on :8080.
#   4. Sidekiq, once Puma answers /up (so migrations have run).
# It also dumps the database to a file every few hours, for backups.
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
DUMP_DIR="${DATA_DIR}/backups"
DUMP_INTERVAL_SECS=$((6 * 60 * 60))
APP_PORT=8080

# setpriv keeps the environment (unlike su/runuser), which the Rails processes need.
as_user() { local u="$1"; shift; setpriv --reuid="$u" --regid="$u" --init-groups env HOME="$(getent passwd "$u" | cut -d: -f6)" "$@"; }
as_postgres() { as_user postgres "$@"; }
as_rails() { as_user rails "$@"; }
# For background processes: replaces the subshell that `&` makes, so that $! is the process itself and gets our signals.
exec_as() { local u="$1"; shift; exec setpriv --reuid="$u" --regid="$u" --init-groups env HOME="$(getent passwd "$u" | cut -d: -f6)" "$@"; }

mkdir -p "${PGDATA}" "${PG_SOCKET_DIR}" "${REDIS_DIR}" "${STORAGE_DIR}" "${DUMP_DIR}"
chmod 0700 "${PGDATA}" "${DUMP_DIR}"
chown postgres:postgres "${PGDATA}" "${PG_SOCKET_DIR}" "${DUMP_DIR}"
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
exec_as postgres postgres -D "${PGDATA}" &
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
exec_as redis redis-server --bind 127.0.0.1 --port 6379 --dir "${REDIS_DIR}" \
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

# --- LLM: the Cloud in a Bottle `llm` service (eg the Bifrost app), when there is one -------------------------------
# cloudinabottle.toml consumes it as shortname "llm". If it answers at boot, Sure's OpenAI-compatible provider is
# pointed at it through the router. The router authenticates the app token from X-OpenHost-Authorization (sent via
# OPENAI_EXTRA_HEADERS) and also from Authorization (OPENAI_ACCESS_TOKEN, which Sure's health probes send alone), and
# strips both before the provider sees the request. The env vars lock only those three settings in Sure's UI: the model
# stays a normal setting, seeded once below.
LLM_BASE="${BOTTLE_ROUTER_URL:-}/api/services/v2/call/llm/openai/v1"
LLM_MODELS_FILE="$(mktemp)"

# Prints available, unavailable (no provider, or the grant is missing) or unknown (anything else, eg the provider is
# restarting).
llm_state() {
  [ -n "${BOTTLE_ROUTER_URL:-}" ] && [ -n "${BOTTLE_APP_TOKEN:-}" ] || { echo unavailable; return; }
  local code
  code="$(curl -sS -o "${LLM_MODELS_FILE}" -w '%{http_code}' --max-time 15 \
    -H "X-OpenHost-Authorization: Bearer ${BOTTLE_APP_TOKEN}" "${LLM_BASE}/models" 2>/dev/null)" || code=000
  case "${code}" in
    200) echo available ;;
    403)
      if grep -q '"grant_url"' "${LLM_MODELS_FILE}" 2>/dev/null; then
        log "The llm service needs the full_access grant; approve it for this app in Cloud in a Bottle" >&2
      fi
      echo unavailable ;;
    503) echo unavailable ;;
    *) echo unknown ;;
  esac
}

# The newest Sonnet, else the newest GPT-5 / GPT-4.1 / GPT-4o, else the first model listed.
llm_pick_model() {
  ruby -rjson -e '
    ids = JSON.parse(File.read(ARGV[0])).fetch("data", []).map { _1["id"].to_s }.reject(&:empty?)
    key = ->(id) { id.scan(/\d+/).map(&:to_i) }
    pick = [/claude-sonnet/, /gpt-5/, /gpt-4\.1/, /gpt-4o/].lazy.map { |re| ids.grep(re).max_by(&key) }.find(&:itself)
    puts(pick || ids.first.to_s)
  ' "${LLM_MODELS_FILE}" 2>/dev/null || true
}

LLM_BOOT_STATE="$(llm_state)"
LLM_DEFAULT_MODEL=""
if [ "${LLM_BOOT_STATE}" = available ]; then
  export OPENAI_URI_BASE="${LLM_BASE}"
  export OPENAI_ACCESS_TOKEN="${BOTTLE_APP_TOKEN}"
  export OPENAI_EXTRA_HEADERS="{\"X-OpenHost-Authorization\": \"Bearer ${BOTTLE_APP_TOKEN}\"}"
  LLM_DEFAULT_MODEL="$(llm_pick_model)"
  log "Using the llm service for AI (default model: ${LLM_DEFAULT_MODEL:-none listed})"
else
  log "No llm service (${LLM_BOOT_STATE}); Sure's AI stays as configured in its own settings"
fi

# --- 3. Puma ---------------------------------------------------------------------------------------------------------
# Upstream's entrypoint enables jemalloc and runs db:prepare before exec'ing the server.
log "Preparing the database and starting Puma on :${APP_PORT}"
exec_as rails ./bin/docker-entrypoint ./bin/rails server &
WEB_PID=$!

# --- 4. Sidekiq ------------------------------------------------------------------------------------------------------
# Wait for Puma (and so for migrations) before starting the worker.
(
  until curl -fsS -o /dev/null "http://127.0.0.1:${APP_PORT}/up"; do
    if ! kill -0 "${WEB_PID}" 2>/dev/null; then exit 1; fi
    sleep 2
  done
  if [ -n "${LLM_DEFAULT_MODEL}" ]; then
    # Seed the model setting once; after that it is the owner's to change in Sure's self-hosting settings.
    as_rails env BOTTLE_LLM_DEFAULT_MODEL="${LLM_DEFAULT_MODEL}" ./bin/rails runner '
      if Setting.openai_model.blank?
        Setting.openai_model = ENV.fetch("BOTTLE_LLM_DEFAULT_MODEL")
        puts "[bottle] Set the AI model to #{Setting.openai_model}"
      end
    ' || log "Could not seed the AI model setting"
  fi
  log "Starting Sidekiq"
  exec_as rails ./bin/docker-entrypoint bundle exec sidekiq
) &
WORKER_PID=$!

# Restart (by exiting: the platform restarts the container) when the llm service comes or goes, so the AI settings
# above follow it. Two agreeing checks in a row, so a provider that is just restarting doesn't bounce Sure.
(
  previous=""
  while sleep 300; do
    state="$(llm_state)"
    if [ "${state}" != unknown ] && [ "${state}" != "${LLM_BOOT_STATE}" ] && [ "${state}" = "${previous}" ]; then
      log "The llm service is now ${state} (was ${LLM_BOOT_STATE} at boot); restarting to pick that up"
      exit 0
    fi
    previous="${state}"
  done
) &
LLM_WATCH_PID=$!

# --- Database dumps --------------------------------------------------------------------------------------------------
# File-level backups copy the data dir while Postgres is writing to it, which can leave a cluster that doesn't start.
# The dump is always a consistent copy. It is left uncompressed so that incremental backups can deduplicate it.
dump_database() {
  local dump="${DUMP_DIR}/${PG_DB}.dump"
  if as_postgres pg_dump -h "${PG_SOCKET_DIR}" -d "${PG_DB}" --format=custom --compress=none --file="${dump}.tmp" \
    && mv "${dump}.tmp" "${dump}"; then
    log "Dumped the database to ${dump}"
  else
    log "WARNING: could not dump the database; ${dump} is missing or out of date"
    rm -f "${dump}.tmp"
  fi
}

(
  # The first dump waits for migrations.
  until curl -fsS -o /dev/null "http://127.0.0.1:${APP_PORT}/up" 2>/dev/null; do sleep 2; done
  while true; do
    dump_database
    sleep "${DUMP_INTERVAL_SECS}"
  done
) &
DUMP_PID=$!

terminate() {
  log "Shutting down"
  kill -TERM "${LLM_WATCH_PID}" "${DUMP_PID}" "${WORKER_PID}" "${WEB_PID}" 2>/dev/null || true
  wait "${WORKER_PID}" "${WEB_PID}" 2>/dev/null || true
  kill -TERM "${REDIS_PID}" 2>/dev/null || true
  # SIGINT is Postgres' "fast" shutdown.
  kill -INT "${PG_PID}" 2>/dev/null || true
  wait "${REDIS_PID}" "${PG_PID}" 2>/dev/null || true
  exit "${1:-0}"
}
trap 'terminate 0' TERM INT

wait -n "${WEB_PID}" "${WORKER_PID}" "${REDIS_PID}" "${PG_PID}" "${LLM_WATCH_PID}" || true
log "A supervised process exited; tearing down"
terminate 1

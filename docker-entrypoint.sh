#!/bin/bash
# Single-container entrypoint for the Altare deployment of Hackers' Pub.
# One container runs all four roles from DEPLOYMENT.md plus Redis 8 and Caddy:
#
#   1. database migrations          mise run migrate
#   2. Redis 8                      127.0.0.1:6379 (data in /data/redis)
#   3. anonymous-read ledger        created in Redis when it is missing
#   4. worker                       prod:graphql-worker (no port)
#   5. interactive GraphQL API      prod:graphql, HTTP_ROLE=interactive, :8080
#   6. protocol HTTP                prod:protocol, :8081
#   7. web UI                       prod:web-next, :3000
#   8. proxy                        Caddy on 0.0.0.0:8001 (the exposed port)
#
# Any role that exits stops the whole container, so there is no silent
# partial state. The container is stopped with SIGTERM in this order:
# proxy, web, protocol, API, worker, then Redis.
#
# Fixed values set here (do not set different values on the host):
#   KV_URL   = redis://127.0.0.1:6379/0
#   API_URL  = http://127.0.0.1:8080/graphql
#   HTTP_HOST = 0.0.0.0
#   MISE_NO_ENV = 1 (there is no .env file in the image)
#
# Optional one-shot hook: when ONESHOT_COMMAND is set and not empty, this
# script runs that command after Redis is ready, stops Redis, and exits with
# the command's exit code. No role starts in that case. Example:
#   ONESHOT_COMMAND="mise run addaccount you@example.com"
set -Eeuo pipefail

log() { printf '[entrypoint] %s\n' "$*" ; }
fatal() { printf '[entrypoint] ERROR: %s\n' "$*" >&2 ; exit 1 ; }

cd /app

export KV_URL="redis://127.0.0.1:6379/0"
export API_URL="http://127.0.0.1:8080/graphql"
export HTTP_HOST="0.0.0.0"
export MISE_NO_ENV="1"

export MODE="${MODE:-production}"
export BEHIND_PROXY="${BEHIND_PROXY:-true}"
export DRIVE_DISK="${DRIVE_DISK:-s3}"

# Fail early with a clear line when a value that the app needs is missing.
for name in ORIGIN SECRET_KEY INSTANCE_ACTOR_KEY DATABASE_URL ; do
    if [ -z "${!name:-}" ] ; then
        fatal "Environment variable $name is not set or empty."
    fi
done

if [ "$DRIVE_DISK" = "s3" ] ; then
    for name in AWS_ACCESS_KEY_ID AWS_SECRET_ACCESS_KEY AWS_REGION S3_BUCKET ; do
        if [ -z "${!name:-}" ] ; then
            fatal "DRIVE_DISK=s3 needs $name, but it is not set or empty."
        fi
    done
    if [ -z "${S3_ENDPOINT:-}" ] ; then
        log "WARNING: S3_ENDPOINT is not set. Cloudflare R2 needs it (for example https://<account-id>.r2.cloudflarestorage.com)."
    fi
fi

declare -A ROLE_OF_PID=()
ROLE_PIDS=()   # worker, api, protocol, web, proxy (start order)
ALL_PIDS=()    # all children, including Redis
REDIS_PID=""
STOPPING=0

register_role() {
    ROLE_OF_PID["$1"]="$2"
    ALL_PIDS+=("$1")
    if [ "$2" != "redis" ] ; then
        ROLE_PIDS+=("$1")
    fi
}

stop_children() {
    if [ "$STOPPING" = 1 ] ; then
        return 0
    fi
    STOPPING=1
    log "Stopping all roles with SIGTERM."
    # Reverse start order: proxy, web, protocol, API, worker.
    local i
    for (( i=${#ROLE_PIDS[@]}-1 ; i>=0 ; i-- )) ; do
        kill -TERM "${ROLE_PIDS[$i]}" 2>/dev/null || true
    done
    for (( i=${#ROLE_PIDS[@]}-1 ; i>=0 ; i-- )) ; do
        wait "${ROLE_PIDS[$i]}" 2>/dev/null || true
    done
    if [ -n "$REDIS_PID" ] ; then
        log "Stopping Redis."
        kill -TERM "$REDIS_PID" 2>/dev/null || true
        wait "$REDIS_PID" 2>/dev/null || true
    fi
}

on_signal() {
    log "Got a stop signal."
    stop_children
    log "All roles stopped."
    exit 0
}
trap on_signal TERM INT

# --- 1. Database migrations -------------------------------------------------
log "Running database migrations (mise run migrate)."
if ! mise run migrate ; then
    fatal "Database migration failed. The container will stop."
fi
log "Database migrations finished."

# --- 2. Redis 8 -------------------------------------------------------------
log "Starting role: redis on 127.0.0.1:6379 (data dir /data/redis)."
mkdir -p /data/redis
redis-server \
    --bind 127.0.0.1 \
    --port 6379 \
    --dir /data/redis \
    --appendonly yes \
    --appendfsync everysec \
    --save "" \
    --maxmemory-policy noeviction &
REDIS_PID=$!
register_role "$REDIS_PID" "redis"

redis_ready=0
for _ in $(seq 1 100) ; do
    if ! kill -0 "$REDIS_PID" 2>/dev/null ; then
        fatal "Redis exited during startup."
    fi
    if redis-cli -h 127.0.0.1 -p 6379 ping 2>/dev/null | grep -q PONG ; then
        redis_ready=1
        break
    fi
    sleep 0.2
done
if [ "$redis_ready" != 1 ] ; then
    fatal "Redis did not answer PING on 127.0.0.1:6379."
fi
log "Redis is ready."

# --- 3. Anonymous-read admission ledger -------------------------------------
# Production API processes refuse to start when this Redis hash is missing.
# Redis is empty on a new /data volume, so create the ledger here. This runs
# before the API starts, so no API process (and no live owner) exists yet.
# Key format and values are from runtime/anonymous-read-admission.ts and
# DEPLOYMENT.md ("Anonymous web read admission").
log "Checking the anonymous-read admission ledger in Redis."
origin_origin=$(node -e 'process.stdout.write(new URL(process.env.ORIGIN).origin)')
admission_key="hackerspub:anonymous-read:v1:$(printf '%s' "$origin_origin" | sha256sum | cut -d' ' -f1)"
admission_limit="${ANONYMOUS_READ_GLOBAL_LIMIT:-8}"
admission_result=$(redis-cli -h 127.0.0.1 -p 6379 --raw EVAL '
    if redis.call("EXISTS", KEYS[1]) ~= 0 then
        return "exists"
    end
    redis.call("HSET", KEYS[1], "format", "1", "limit", ARGV[1])
    return "initialized"' 1 "$admission_key" "$admission_limit")
case "$admission_result" in
    initialized)
        log "Created admission ledger $admission_key with limit $admission_limit."
        ;;
    exists)
        log "Admission ledger $admission_key already exists. Left unchanged."
        ;;
    *)
        fatal "Cannot create or check the admission ledger in Redis (EVAL result: '$admission_result')."
        ;;
esac

# --- Optional one-shot command ----------------------------------------------
# Runs after Redis is ready, in /app, with the same exported env as the roles.
# Then Redis stops and the container exits with the command's exit code.
if [ -n "${ONESHOT_COMMAND:-}" ] ; then
    log "Running one-shot command: $ONESHOT_COMMAND"
    oneshot_status=0
    bash -lc "$ONESHOT_COMMAND" || oneshot_status=$?
    log "One-shot command exited with status $oneshot_status. Stopping Redis."
    stop_children
    log "Redis stopped. One-shot mode done."
    exit "$oneshot_status"
fi

# --- 4. Worker --------------------------------------------------------------
# Exactly one worker. It has no HTTP port and must never sit behind a proxy.
log "Starting role: graphql-worker."
(
    cd /app/graphql
    exec env WORKER_HEALTH_FILE=/tmp/hackerspub-graphql-worker.health \
        node --enable-source-maps --import temporal-polyfill/global \
        --import ./instrument.ts worker.ts
) &
register_role "$!" "graphql-worker"

# --- 5. Interactive GraphQL API ---------------------------------------------
log "Starting role: graphql (HTTP_ROLE=interactive, 0.0.0.0:8080)."
(
    cd /app/graphql
    exec env HTTP_ROLE=interactive HTTP_PORT=8080 \
        node --enable-source-maps --import temporal-polyfill/global \
        --import ./instrument.ts main.ts
) &
register_role "$!" "graphql"

# --- 6. Protocol HTTP -------------------------------------------------------
log "Starting role: protocol (HTTP_ROLE=protocol, 0.0.0.0:8081)."
(
    cd /app/graphql
    exec env HTTP_ROLE=protocol HTTP_PORT=8081 \
        node --enable-source-maps --import temporal-polyfill/global \
        --import ./instrument.ts protocol.ts
) &
register_role "$!" "protocol"

# --- 7. Web UI --------------------------------------------------------------
log "Starting role: web-next (0.0.0.0:3000)."
(
    cd /app/web-next
    exec env HOST=0.0.0.0 PORT=3000 NITRO_PORT=3000 \
        node --enable-source-maps --import ./instrument.server.mjs \
        .output/server/index.mjs
) &
register_role "$!" "web-next"

# --- 8. Proxy ---------------------------------------------------------------
log "Starting role: proxy (Caddy on 0.0.0.0:8001)."
caddy run --config /etc/caddy/Caddyfile --adapter caddyfile &
register_role "$!" "proxy"

log "All roles started. Proxy listens on port 8001. Watch the first line of a failure for the role name."

# --- Supervision ------------------------------------------------------------
# If any child exits, stop everything and exit non-zero so Docker (or Altare)
# can restart the container. Do not leave a half-running stack.
while true ; do
    status=0
    dead_pid=""
    wait -n -p dead_pid "${ALL_PIDS[@]}" || status=$?
    if [ "$STOPPING" = 1 ] ; then
        exit 0
    fi
    name="${ROLE_OF_PID[$dead_pid]:-unknown role}"
    log "Role '$name' (pid ${dead_pid:-?}) exited with status $status. Stopping the container."
    stop_children
    exit 1
done

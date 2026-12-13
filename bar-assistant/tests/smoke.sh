#!/usr/bin/env bash
###############################################################################
# Boot smoke test for the Bar Assistant HA add-on image.
#
# Builds nothing; expects an already-built image (default tag ha-bar-assistant:test,
# override with $IMAGE). Boots it the way Home Assistant would -- a NAMED volume
# mounted at /data with a seeded options.json -- waits for the stack to come up,
# then asserts every published route plus static upload serving.
#
# A NAMED volume is used deliberately (not a bind mount): on Docker Desktop
# (virtiofs) an in-container chown to www-data does not stick on a bind mount, so
# Meilisearch would hit "Permission denied (os error 13)" on /data/meilisearch --
# a test artifact that does NOT happen on a real HA volume. See CLAUDE.md.
#
# Usage:  IMAGE=ha-bar-assistant:test ./tests/smoke.sh
#         PLATFORM=linux/arm64 IMAGE=... ./tests/smoke.sh   # emulated arch
# Exit 0 = all checks passed; non-zero = a check failed (CI gate).
###############################################################################
set -euo pipefail

IMAGE="${IMAGE:-ha-bar-assistant:test}"
# When the image's arch differs from the host (e.g. CI runs the arm64 build on an
# amd64 runner under QEMU), docker run warns and guesses unless told the platform.
# Pass PLATFORM (e.g. linux/arm64) to make it explicit and silence the mismatch.
PLATFORM="${PLATFORM:-}"
PLATFORM_ARG=()
[ -n "$PLATFORM" ] && PLATFORM_ARG=(--platform "$PLATFORM")
PORT="${PORT:-2118}"
VOLUME="ba-smoke-data"
BACKUP_VOLUME="ba-smoke-backups"
CONTAINER="ba-smoke"
BASE="http://localhost:${PORT}"
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
CONFIG="${SCRIPT_DIR}/../config.yaml"
# Python image for tests/supervisor_backup.py (the Supervisor backup emulation).
PY_IMAGE="${PY_IMAGE:-python:3.14-alpine}"

cleanup() {
    docker rm -f "$CONTAINER" >/dev/null 2>&1 || true
    docker volume rm "$VOLUME" "$BACKUP_VOLUME" >/dev/null 2>&1 || true
}
trap cleanup EXIT
cleanup

echo "==> Seeding /data/options.json into a named volume"
docker volume create "$VOLUME" >/dev/null
docker run --rm -v "$VOLUME":/data alpine:3.20 sh -c 'printf "%s" "$1" > /data/options.json' _ \
  '{"MEILI_MASTER_KEY":"super-secret-key-987654321","BASE_URL":"http://localhost:2118","ALLOW_REGISTRATION":true}'

echo "==> Starting $IMAGE${PLATFORM:+ (platform $PLATFORM)}"
start_container() {  # a fresh container on the same /data, as Supervisor does on every start
    docker rm -f "$CONTAINER" >/dev/null 2>&1 || true
    docker run -d "${PLATFORM_ARG[@]}" --name "$CONTAINER" -p "${PORT}:2118" -v "$VOLUME":/data "$IMAGE" >/dev/null
}
start_container

echo "==> Waiting for the stack to boot (up to 180s)"
ready=""
for _ in $(seq 1 90); do
    if curl -fsS "${BASE}/bar/api/server/version" >/dev/null 2>&1; then
        ready=1; break
    fi
    sleep 2
done
if [ -z "$ready" ]; then
    echo "!! Stack did not come up in time. Container logs:" >&2
    docker logs "$CONTAINER" 2>&1 | tail -n 80 >&2
    exit 1
fi

fail=0
check() {  # check <description> <expected-status> <url>
    local desc="$1" want="$2" url="$3" got
    got="$(curl -s -o /dev/null -w '%{http_code}' "$url")"
    if [ "$got" = "$want" ]; then
        echo "  ok   [$got] $desc"
    else
        echo "  FAIL [$got, want $want] $desc -> $url"; fail=1
    fi
}

echo "==> Checking routes"
check "Salt Rim UI (/)"                "200" "${BASE}/"
check "config.js generated"            "200" "${BASE}/config.js"
check "Bar Assistant API version"      "200" "${BASE}/bar/api/server/version"
check "Meilisearch health"             "200" "${BASE}/search/health"

echo "==> Checking config.js reflects seeded options"
cfg="$(curl -s "${BASE}/config.js")"
echo "$cfg" | grep -q "localhost:2118/bar"    || { echo "  FAIL config.js missing API_URL"; fail=1; }
echo "$cfg" | grep -q "localhost:2118/search" || { echo "  FAIL config.js missing MEILISEARCH_URL"; fail=1; }
[ "$fail" = 0 ] && echo "  ok   config.js contains API_URL + MEILISEARCH_URL"

# config.js changes on every option change and add-on update (it carries the
# Salt Rim VERSION shown in Settings > About), so it must be revalidated, never
# served from a long-lived browser cache.
cc="$(curl -sI "${BASE}/config.js" | tr -d '\r' | grep -i '^cache-control:' | cut -d' ' -f2-)"
if [ "$cc" = "no-cache" ]; then
    echo "  ok   config.js Cache-Control: no-cache"
else
    echo "  FAIL config.js Cache-Control is '${cc}', want 'no-cache'"; fail=1
fi

echo "==> Checking Meilisearch reports available"
curl -s "${BASE}/search/health" | grep -q '"status":"available"' \
    && echo "  ok   meilisearch available" \
    || { echo "  FAIL meilisearch not available"; fail=1; }

# ---------------------------------------------------------------------------
# Write path on a FRESH install, before any restart. Every check above is a
# read, which is how a root-owned SQLite DB slipped through: the base's 99-bass
# runs `artisan migrate` as root (USER root), so on first boot it CREATED the DB
# root:root 0644, and php-fpm (www-data) got "attempt to write a readonly
# database" until a restart re-ran ba-prep's chown. Registering a user is the
# first write any real install does, so it must succeed on this very first boot.
# We then log in (writes a token) and assert the file is www-data-owned.
# ---------------------------------------------------------------------------
echo "==> Checking the API can write on a fresh install (register + login)"
api_post() {  # api_post <path> <json> -> prints body, then HTTP code on last line
    curl -s -w '\n%{http_code}' -H 'Content-Type: application/json' -H 'Accept: application/json' \
        -d "$2" "${BASE}/bar/api$1"
}
SMOKE_USER='{"name":"Smoke","email":"smoke@example.com","password":"Smoke-test-pass-123!"}'
out="$(api_post /auth/register "$SMOKE_USER")"; code="${out##*$'\n'}"
if [ "$code" = 200 ] || [ "$code" = 201 ]; then
    echo "  ok   [$code] user registered"
else
    echo "  FAIL [$code] registration (want 200/201): $(printf '%s' "${out%$'\n'*}" | tr -d '\n' | head -c 300)"; fail=1
fi
out="$(api_post /auth/login '{"email":"smoke@example.com","password":"Smoke-test-pass-123!"}')"; code="${out##*$'\n'}"
if [ "$code" = 200 ] && echo "$out" | grep -q '"token"'; then
    echo "  ok   [$code] login issued a token"
else
    echo "  FAIL [$code] login (want 200 + token): $(printf '%s' "${out%$'\n'*}" | tr -d '\n' | head -c 300)"; fail=1
fi
owner="$(docker exec "$CONTAINER" sh -c 'stat -c %U "${DB_DATABASE:-/data/bar-assistant/database.ba3.sqlite}"' 2>/dev/null || true)"
if [ "$owner" = www-data ]; then
    echo "  ok   SQLite DB owned by www-data"
else
    echo "  FAIL SQLite DB owned by '${owner:-?}' (want www-data)"; fail=1
fi

echo "==> Checking static upload serving (regression guard for the 403 traversal fix)"
docker exec -u 0 "$CONTAINER" sh -c \
  'mkdir -p /data/bar-assistant/uploads/cocktails/1 && printf JPEG > /data/bar-assistant/uploads/cocktails/1/x.jpg && chown -R www-data:www-data /data/bar-assistant/uploads'
check "upload served as static asset"  "200" "${BASE}/bar/uploads/cocktails/1/x.jpg"

echo "==> Checking the container HEALTHCHECK reports healthy (up to 60s)"
# The Dockerfile HEALTHCHECK starts "starting" during the start-period; poll
# until Docker flips it to "healthy" so we exercise the instruction itself, not
# just the underlying routes. A "none" status means no HEALTHCHECK is set.
health=""
for _ in $(seq 1 30); do
    health="$(docker inspect -f '{{if .State.Health}}{{.State.Health.Status}}{{else}}none{{end}}' "$CONTAINER" 2>/dev/null || echo none)"
    [ "$health" = "healthy" ] && break
    [ "$health" = "none" ] && break
    sleep 2
done
if [ "$health" = "healthy" ]; then
    echo "  ok   container reports healthy"
else
    echo "  FAIL container health = '${health:-unknown}' (want healthy)"; fail=1
fi

# ---------------------------------------------------------------------------
# Upgrade-path test: simulate the bundled Meilisearch engine being started on a
# /data created by a DIFFERENT version. We stamp a version into the on-disk
# Meilisearch VERSION file (read by ba-prep's guard BEFORE the engine starts) and
# restart. ba-prep must purge the stale DB so the engine boots clean; if the
# purge fails, Meilisearch refuses to boot on the incompatible DB and the
# container never reaches healthy -- so this phase fails. (We don't assert the
# index repopulated, only that it boots healthy and the stale DB was purged.)
#
# We stamp 1.0.0 deliberately: it sits well below any realistic bundled engine,
# so the major.minor mismatch (and thus the purge) holds no matter which
# Meilisearch the image ships -- this also covers an image ROLLBACK to an older
# engine, where the on-disk DB is NEWER than the engine. A nearer value like
# 1.15.0 would falsely MATCH if the image were ever bundled with 1.15.
# ---------------------------------------------------------------------------
echo "==> Upgrade-path test: seed an old Meilisearch DB version and restart"
docker stop "$CONTAINER" >/dev/null
docker run --rm -v "$VOLUME":/data alpine:3.20 sh -c 'printf "1.0.0\n" > /data/meilisearch/VERSION'
docker start "$CONTAINER" >/dev/null

echo "==> Waiting for the stack to come back up after the simulated upgrade (up to 180s)"
ready=""
for _ in $(seq 1 90); do
    if curl -fsS "${BASE}/bar/api/server/version" >/dev/null 2>&1; then ready=1; break; fi
    sleep 2
done
if [ -z "$ready" ]; then
    echo "  FAIL stack did not come back up after the simulated upgrade"; fail=1
    docker logs "$CONTAINER" 2>&1 | tail -n 80 >&2
fi

check "Meilisearch health after upgrade" "200" "${BASE}/search/health"

echo "==> Confirming the stale Meilisearch DB was purged (VERSION no longer 1.0.x)"
upv="$(docker run --rm -v "$VOLUME":/data alpine:3.20 sh -c 'cat /data/meilisearch/VERSION 2>/dev/null' || true)"
case "$upv" in
    1.0.*) echo "  FAIL stale VERSION ($upv) still present -- purge did not run"; fail=1 ;;
    "")    echo "  FAIL no VERSION file after upgrade boot"; fail=1 ;;
    *)     echo "  ok   stale DB purged; Meilisearch recreated VERSION ($upv)" ;;
esac

echo "==> Confirming the container is healthy again after the upgrade (up to 60s)"
health=""
for _ in $(seq 1 30); do
    health="$(docker inspect -f '{{if .State.Health}}{{.State.Health.Status}}{{else}}none{{end}}' "$CONTAINER" 2>/dev/null || echo none)"
    [ "$health" = "healthy" ] && break
    [ "$health" = "none" ] && break
    sleep 2
done
if [ "$health" = "healthy" ]; then
    echo "  ok   container healthy after upgrade"
else
    echo "  FAIL container health = '${health:-unknown}' after upgrade (want healthy)"; fail=1
fi

# ---------------------------------------------------------------------------
# Home Assistant backup + restore. Drives the hooks exactly as Supervisor does:
# backup_pre/backup_post from config.yaml run through `docker exec` (no shell),
# and tests/supervisor_backup.py reproduces how Supervisor tars /data (pruning
# backup_exclude globs the way it matches them) and how a restore lays it back
# down (root-owned copies), then a NEW container boots on it. Covered:
#   1. hot backup of a running add-on -> restore -> data, uploads, APP_KEY and
#      search all come back, writes made after the backup are gone, DB writable;
#   2. a backup interrupted before backup_post -> next boot keeps the live DB;
#   3. a backup taken while the add-on is stopped (no hooks) -> restore works and
#      the search index (left out of every backup) is rebuilt.
# ---------------------------------------------------------------------------
wait_api() {  # wait_api <what> -> 0 once the API answers (up to 180s)
    for _ in $(seq 1 90); do
        curl -fsS "${BASE}/bar/api/server/version" >/dev/null 2>&1 && return 0
        sleep 2
    done
    echo "  FAIL stack did not come up after $1"; fail=1
    docker logs "$CONTAINER" 2>&1 | tail -n 80 >&2
    return 1
}
wait_healthy() {  # wait_healthy <what>
    local h=""
    for _ in $(seq 1 30); do
        h="$(docker inspect -f '{{if .State.Health}}{{.State.Health.Status}}{{else}}none{{end}}' "$CONTAINER" 2>/dev/null || echo none)"
        [ "$h" = healthy ] || [ "$h" = none ] && break
        sleep 2
    done
    if [ "$h" = healthy ]; then echo "  ok   container healthy after $1"
    else echo "  FAIL container health = '${h:-unknown}' after $1 (want healthy)"; fail=1; fi
}
expect() {  # expect <description> <command...> -> ok/FAIL on the command's status
    local desc="$1"; shift
    if "$@"; then echo "  ok   $desc"; else echo "  FAIL $desc"; fail=1; fi
}
json_field() { sed -n "s/.*\"$1\":\"\([^\"]*\)\".*/\1/p" | head -1; }
login_token() {  # login_token <email> -> bearer token, empty on failure
    api_post /auth/login "{\"email\":\"$1\",\"password\":\"Smoke-test-pass-123!\"}" | json_field token
}
authed() {  # authed <token> <curl args...> against the API, scoped to bar 1
    local tok="$1"; shift
    curl -s -H 'Content-Type: application/json' -H 'Accept: application/json' \
        -H "Authorization: Bearer ${tok}" -H 'Bar-Assistant-Bar-Id: 1' "$@"
}
add_ingredient() {  # add_ingredient <token> <name> -> HTTP code
    authed "$1" -o /dev/null -w '%{http_code}' -d "{\"name\":\"$2\",\"strength\":40}" "${BASE}/bar/api/ingredients"
}
has_ingredient() {  # has_ingredient <token> <name> (via the API, i.e. SQLite)
    authed "$1" "${BASE}/bar/api/ingredients?per_page=100" | grep -q "\"name\":\"$2\""
}
searchable() {  # searchable <token> <name>: found through Meilisearch with the
                # bar's own scoped search token, as the web UI does (up to 90s)
    local st
    for _ in $(seq 1 45); do
        st="$(authed "$1" "${BASE}/bar/api/bars/1" | json_field search_token)"
        if [ -n "$st" ] && curl -s -H "Authorization: Bearer ${st}" -H 'Content-Type: application/json' \
            -d "{\"q\":\"$2\"}" "${BASE}/search/indexes/ingredients/search" | grep -q "\"name\":\"$2\""; then
            return 0
        fi
        sleep 2
    done
    return 1
}
in_data() { docker run --rm -v "$VOLUME":/data alpine:3.20 sh -c "$1"; }
supervisor() {  # supervisor backup|restore <tar> [globs...]
    docker run --rm -v "$VOLUME":/data/addons/data/local_bar-assistant \
        -v "$BACKUP_VOLUME":/backup -v "${SCRIPT_DIR}":/t:ro "$PY_IMAGE" \
        python3 /t/supervisor_backup.py "$1" /data/addons/data/local_bar-assistant "/backup/$2" "${@:3}"
}
cfg() { sed -n "s/^$1:[[:space:]]*//p" "$CONFIG" | head -1; }

echo "==> Backup: reading the add-on's backup settings from config.yaml"
# `backup:` is left unset in config.yaml because hot is Supervisor's default.
BACKUP_MODE="$(cfg backup)"; BACKUP_MODE="${BACKUP_MODE:-hot}"
BACKUP_PRE="$(cfg backup_pre)"; BACKUP_POST="$(cfg backup_post)"
mapfile -t EXCLUDES < <(awk '/^backup_exclude:/{f=1;next} f&&/^[^[:space:]#]/{f=0} f&&/^[[:space:]]*- /{sub(/^[[:space:]]*- */,"");print}' "$CONFIG")
expect "backup: hot with backup_pre/backup_post hooks" \
    test "$BACKUP_MODE" = hot -a -n "$BACKUP_PRE" -a -n "$BACKUP_POST"
echo "       excluding: ${EXCLUDES[*]}"

echo "==> Backup: seeding data (bar + ingredient) and checking it is searchable"
TOKEN="$(login_token smoke@example.com)"
authed "$TOKEN" -o /dev/null -X POST -d '{"name":"Smoke bar"}' "${BASE}/bar/api/bars"
expect "ingredient created" test "$(add_ingredient "$TOKEN" "Smoketest Gin")" = 201
expect "ingredient searchable before the backup" searchable "$TOKEN" "Smoketest Gin"
KEY_BEFORE="$(in_data 'cat /data/bar-assistant/app-key')"
expect "APP_KEY persisted in /data" test -n "$KEY_BEFORE"

echo "==> Backup: hot backup of the running add-on (pre hook, tar, post hook)"
# shellcheck disable=SC2086  # Supervisor splits the command into argv the same way
expect "backup_pre succeeded" docker exec "$CONTAINER" $BACKUP_PRE
# A write landing between the snapshot and the tar: it reaches the hot copy of
# the live DB file but not the snapshot. Its absence after the restore proves
# the restore used the snapshot rather than the live file copy.
out="$(api_post /auth/register '{"name":"During","email":"during@example.com","password":"Smoke-test-pass-123!"}')"
expect "write during the backup" test "${out##*$'\n'}" = 201
supervisor backup hot.tar "${EXCLUDES[@]}"
# shellcheck disable=SC2086
expect "backup_post succeeded" docker exec "$CONTAINER" $BACKUP_POST
expect "backup_post removed the snapshot" in_data '[ ! -e /data/bar-assistant/ha-backup ] && [ ! -e /data/bar-assistant/.ha-backup-pending ]'
listing="$(docker run --rm -v "$BACKUP_VOLUME":/backup alpine:3.20 tar -tf /backup/hot.tar)"
for want in data/options.json data/bar-assistant/app-key data/bar-assistant/ha-backup/database.sqlite \
            data/bar-assistant/uploads/cocktails/1/x.jpg; do
    expect "backup contains $want" grep -qx "$want" <<<"$listing"
done
for unwanted in data/meilisearch data/bar-assistant/.ha-backup-pending data/bar-assistant/temp; do
    expect "backup leaves out $unwanted" bash -c '! grep -q "^$1\(/\|$\)" <<<"$2"' _ "$unwanted" "$listing"
done

echo "==> Backup: a change made after the backup (must be gone after the restore)"
out="$(api_post /auth/register '{"name":"After","email":"after@example.com","password":"Smoke-test-pass-123!"}')"
expect "post-backup user registered" test "${out##*$'\n'}" = 201

echo "==> Restore: hot backup into a fresh container"
docker stop -t 10 "$CONTAINER" >/dev/null
supervisor restore hot.tar
start_container
if wait_api "the restore"; then
    wait_healthy "the restore"
    expect "boot installed the backup's database snapshot" \
        bash -c 'docker logs "$1" 2>&1 | grep -q "installing its database snapshot"' _ "$CONTAINER"
    TOKEN="$(login_token smoke@example.com)"
    expect "backed-up user can log in" test -n "$TOKEN"
    expect "post-backup user is gone (DB rolled back to the backup)" test -z "$(login_token after@example.com)"
    expect "restore used the snapshot, not the hot copy of the live DB" test -z "$(login_token during@example.com)"
    expect "backed-up ingredient restored" has_ingredient "$TOKEN" "Smoketest Gin"
    expect "search index rebuilt; bar search token works" searchable "$TOKEN" "Smoketest Gin"
    check "backed-up upload served"   "200" "${BASE}/bar/uploads/cocktails/1/x.jpg"
    expect "APP_KEY survived the restore" test "$(in_data 'cat /data/bar-assistant/app-key')" = "$KEY_BEFORE"
    expect "API runs with the restored APP_KEY" \
        bash -c '[ "$(docker exec "$1" sed -n "s/^APP_KEY=//p" /var/www/cocktails/.env)" = "$2" ]' _ "$CONTAINER" "$KEY_BEFORE"
    expect "restored DB owned by www-data" \
        test "$(docker exec "$CONTAINER" stat -c %U /data/bar-assistant/database.ba3.sqlite)" = www-data
    expect "restored DB is writable (new ingredient)" test "$(add_ingredient "$TOKEN" "Restored Vermouth")" = 201
fi

echo "==> Interrupted backup: backup_pre ran, backup_post never did, then a restart"
# shellcheck disable=SC2086
expect "backup_pre succeeded" docker exec "$CONTAINER" $BACKUP_PRE
expect "write after the snapshot" test "$(add_ingredient "$TOKEN" "Interrupted Rum")" = 201
docker stop -t 10 "$CONTAINER" >/dev/null
start_container
if wait_api "the interrupted backup"; then
    expect "boot discarded the stale snapshot" \
        bash -c 'docker logs "$1" 2>&1 | grep -q "discarding the snapshot of an interrupted backup"' _ "$CONTAINER"
    TOKEN="$(login_token smoke@example.com)"
    expect "live DB kept (write after the snapshot survived)" has_ingredient "$TOKEN" "Interrupted Rum"
    expect "snapshot cleaned up" in_data '[ ! -e /data/bar-assistant/ha-backup ] && [ ! -e /data/bar-assistant/.ha-backup-pending ]'
fi

echo "==> Stopped backup: add-on not running, so Supervisor runs no hooks"
docker stop -t 10 "$CONTAINER" >/dev/null
supervisor backup stopped.tar "${EXCLUDES[@]}"
supervisor restore stopped.tar
start_container
if wait_api "the stopped-backup restore"; then
    wait_healthy "the stopped-backup restore"
    TOKEN="$(login_token smoke@example.com)"
    expect "data restored from a stopped backup" has_ingredient "$TOKEN" "Interrupted Rum"
    expect "search index rebuilt after the stopped-backup restore" searchable "$TOKEN" "Interrupted Rum"
fi

# ---------------------------------------------------------------------------
# Graceful stop: stop the container exactly as HA Supervisor does -- with the
# image's own STOPSIGNAL and Supervisor's default 10s timeout -- and require a
# clean exit (code 0) well inside it. s6-overlay's PID 1 only shuts down on
# SIGTERM; the base image's inherited STOPSIGNAL SIGQUIT is a no-op for it, so
# without the Dockerfile's `STOPSIGNAL SIGTERM` this times out and Docker
# SIGKILLs the stack (exit 137).
# ---------------------------------------------------------------------------
echo "==> Checking graceful stop (image STOPSIGNAL, 10s timeout like HA)"
t0=$SECONDS
docker stop -t 10 "$CONTAINER" >/dev/null
dt=$((SECONDS - t0))
code="$(docker inspect -f '{{.State.ExitCode}}' "$CONTAINER")"
if [ "$code" = 0 ] && [ "$dt" -lt 8 ]; then
    echo "  ok   stopped cleanly in ${dt}s (exit $code)"
else
    echo "  FAIL stop took ${dt}s with exit $code (want exit 0 well under 10s;"
    echo "       137 = SIGKILLed after the timeout -- check STOPSIGNAL)"; fail=1
fi

if [ "$fail" != 0 ]; then
    echo "==> SMOKE TEST FAILED" >&2
    docker logs "$CONTAINER" 2>&1 | tail -n 80 >&2
    exit 1
fi
echo "==> SMOKE TEST PASSED"

#!/usr/bin/env bash
# acceptance: two simulated devices sync through a real CouchDB.
#
# Starts a throwaway couchdb:3 on 127.0.0.1 (port 5986 by default), makes the
# database and one user per device (members-only, as on the Pi), runs
# `swift run sync-acceptance`, and removes the container on any exit.
# Needs Docker running. Never touches the Pi. Passwords are generated into a
# temp dir and never printed.
#
#   tools/sync_acceptance.sh            # exit 0 = ACCEPTANCE PASSED
set -euo pipefail

PORT="${COUCH_PORT:-5986}"
NAME="kev413-acceptance-$$"
DB=shots
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
SECRETS="$(mktemp -d)"

cleanup() {
    docker rm -f "$NAME" >/dev/null 2>&1 || true
    rm -rf "$SECRETS"
}
trap cleanup EXIT

docker info >/dev/null 2>&1 || { echo "Docker is not running"; exit 2; }

openssl rand -hex 16 >"$SECRETS/admin"
openssl rand -hex 16 >"$SECRETS/a"
openssl rand -hex 16 >"$SECRETS/b"

docker run -d --name "$NAME" -p "127.0.0.1:$PORT:5984" \
    -e COUCHDB_USER=admin -e COUCHDB_PASSWORD="$(cat "$SECRETS/admin")" \
    couchdb:3 >/dev/null
BASE="http://127.0.0.1:$PORT"
for _ in $(seq 1 60); do
    curl -sf "$BASE/_up" >/dev/null 2>&1 && break
    sleep 1
done
curl -sf "$BASE/_up" >/dev/null || { echo "CouchDB did not come up"; exit 2; }

admin() { curl -sf -u "admin:$(cat "$SECRETS/admin")" -H 'Content-Type: application/json' "$@" >/dev/null; }
admin -X PUT "$BASE/_users"
admin -X PUT "$BASE/_replicator"
admin -X PUT "$BASE/$DB"
for device in a b; do
    admin -X PUT "$BASE/_users/org.couchdb.user:device-$device" \
        -d "{\"name\":\"device-$device\",\"type\":\"user\",\"roles\":[],\"password\":\"$(cat "$SECRETS/$device")\"}"
done
admin -X PUT "$BASE/$DB/_security" \
    -d '{"admins":{"names":[],"roles":[]},"members":{"names":["device-a","device-b"],"roles":[]}}'
status="$(curl -s -o /dev/null -w '%{http_code}' "$BASE/$DB")"
echo "unauthenticated read -> HTTP $status (expect 401)"
[ "$status" = 401 ] || exit 1
echo "CouchDB $(curl -s "$BASE/" | sed -n 's/.*"version":"\([^"]*\)".*/\1/p')"

cd "$ROOT/Core"
COUCH_DB_URL="$BASE/$DB" \
    DEVICE_A_PASSWORD="$(cat "$SECRETS/a")" \
    DEVICE_B_PASSWORD="$(cat "$SECRETS/b")" \
    swift run sync-acceptance

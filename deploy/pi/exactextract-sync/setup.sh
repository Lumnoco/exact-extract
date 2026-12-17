#!/usr/bin/env bash
# Runs ON THE PI, in ~/exactextract-sync.
#
# First run: generates the admin and per-device passwords into .env (chmod 600)
# and never prints them. Every run: starts the container, then creates the
# database and the device logins idempotently, as tools/sync_acceptance.sh does.
#
#   ./setup.sh
set -euo pipefail
cd "$(dirname "$0")"

umask 077
if [ ! -f .env ]; then
    {
        echo "COUCHDB_ADMIN_PASSWORD=$(openssl rand -hex 16)"
        echo "DEVICE_IPHONE_PASSWORD=$(openssl rand -hex 16)"
        echo "DEVICE_IPAD_PASSWORD=$(openssl rand -hex 16)"
    } > .env
    echo "wrote .env (passwords not shown)"
fi
chmod 600 .env
mkdir -p data
# shellcheck disable=SC1091
. ./.env

docker compose up -d

BASE=http://127.0.0.1:5984
DB=exactextract
for _ in $(seq 1 60); do
    curl -sf "$BASE/_up" >/dev/null 2>&1 && break
    sleep 1
done
curl -sf "$BASE/_up" >/dev/null || { echo "CouchDB did not come up"; exit 1; }

# Credentials go through a curl config on stdin, never on a command line.
admin() {
    printf 'user = "admin:%s"\n' "$COUCHDB_ADMIN_PASSWORD" |
        curl -s -o /dev/null -w '%{http_code}' -K - -H 'Content-Type: application/json' "$@"
}
expect() {  # expect <what> <codes...> -- <curl args>
    local what=$1; shift
    local ok=()
    while [ "$1" != "--" ]; do ok+=("$1"); shift; done
    shift
    local code
    code=$(admin "$@")
    for c in "${ok[@]}"; do [ "$code" = "$c" ] && { echo "ok    $what ($code)"; return; }; done
    echo "FAIL  $what (HTTP $code)"; exit 1
}

# 412 = already exists, which is fine on a re-run.
expect "_users"      201 412 -- -X PUT "$BASE/_users"
expect "_replicator" 201 412 -- -X PUT "$BASE/_replicator"
expect "$DB"         201 412 -- -X PUT "$BASE/$DB"

user() {  # user <name> <password>
    local id="org.couchdb.user:$1"
    local rev
    rev=$(printf 'user = "admin:%s"\n' "$COUCHDB_ADMIN_PASSWORD" |
        curl -s -K - "$BASE/_users/$id" | sed -n 's/.*"_rev":"\([^"]*\)".*/\1/p')
    # The body holds a password, so it goes in a 0600 file, not on argv.
    local body
    body=$(mktemp)
    printf '{"name":"%s","type":"user","roles":[],"password":"%s"%s}' \
        "$1" "$2" "${rev:+,\"_rev\":\"$rev\"}" > "$body"
    expect "login $1" 201 -- -X PUT "$BASE/_users/$id" -d @"$body"
    rm -f "$body"
}
user device-iphone "$DEVICE_IPHONE_PASSWORD"
user device-ipad "$DEVICE_IPAD_PASSWORD"

expect "$DB members-only" 200 -- -X PUT "$BASE/$DB/_security" \
    -d '{"admins":{"names":[],"roles":[]},"members":{"names":["device-iphone","device-ipad"],"roles":[]}}'

anon=$(curl -s -o /dev/null -w '%{http_code}' "$BASE/$DB")
echo "unauthenticated read -> HTTP $anon (expect 401)"
[ "$anon" = 401 ]
echo "SETUP OK"

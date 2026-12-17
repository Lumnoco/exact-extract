#!/usr/bin/env bash
# run the two-device acceptance against the REAL CouchDB on the Pi,
# in a throwaway database with throwaway logins, all removed on exit.
#
# Never touches the `exactextract` database or the device-iphone/device-ipad
# logins. The Pi's admin password stays on the Pi: the remote half sources
# its .env. Test passwords are generated here, sent over ssh stdin, never
# printed or put on a command line.
#
#   tools/sync_acceptance_pi.sh        # exit 0 = ACCEPTANCE PASSED
set -euo pipefail
# Device IDs and hosts live in tools/local.env (git-ignored; see local.env.example).
[ -f "$(dirname "$0")/local.env" ] && . "$(dirname "$0")/local.env"
PI=${PI:-${EE_PI_SSH:?set EE_PI_SSH in tools/local.env}}
PI_DIR=${EE_PI_SYNC_DIR:-/home/pi/exactextract-sync}
HOST=${PI#*@}
DB=acceptance-tmp
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
SECRETS="$(mktemp -d)"
chmod 700 "$SECRETS"

# Runs on the Pi. $1 = setup|teardown; stdin = "pwA pwB" for setup.
REMOTE='set -euo pipefail
cd '"$PI_DIR"'; . ./.env
B=http://127.0.0.1:5984; DB='"$DB"'
a() { printf "user = \"admin:%s\"\n" "$COUCHDB_ADMIN_PASSWORD" | curl -s -o /dev/null -w "%{http_code}" -K - -H "Content-Type: application/json" "$@"; }
rev() { printf "user = \"admin:%s\"\n" "$COUCHDB_ADMIN_PASSWORD" | curl -s -K - "$B/$1" | sed -n "s/.*\"_rev\":\"\([^\"]*\)\".*/\1/p"; }
if [ "$1" = setup ]; then
  read -r PA PB
  echo "create $DB -> $(a -X PUT "$B/$DB")"
  umask 077; f=$(mktemp)
  for d in a b; do
    [ $d = a ] && p=$PA || p=$PB
    printf "{\"name\":\"device-%s\",\"type\":\"user\",\"roles\":[],\"password\":\"%s\"}" $d "$p" > "$f"
    echo "login device-$d -> $(a -X PUT "$B/_users/org.couchdb.user:device-$d" -d @"$f")"
  done
  rm -f "$f"
  echo "members -> $(a -X PUT "$B/$DB/_security" -d "{\"admins\":{\"names\":[],\"roles\":[]},\"members\":{\"names\":[\"device-a\",\"device-b\"],\"roles\":[]}}")"
else
  echo "delete $DB -> $(a -X DELETE "$B/$DB")"
  for d in a b; do
    r=$(rev "_users/org.couchdb.user:device-$d")
    [ -n "$r" ] && echo "delete login device-$d -> $(a -X DELETE "$B/_users/org.couchdb.user:device-$d?rev=$r")"
  done
fi'

cleanup() {
    ssh -o BatchMode=yes "$PI" "bash -s teardown" <<<"$REMOTE" || true
    rm -rf "$SECRETS"
}
trap cleanup EXIT

openssl rand -hex 16 >"$SECRETS/a"
openssl rand -hex 16 >"$SECRETS/b"
# Remote script via -c, passwords on stdin.
printf '%s %s\n' "$(cat "$SECRETS/a")" "$(cat "$SECRETS/b")" |
    ssh -o BatchMode=yes "$PI" "bash -c $(printf %q "$REMOTE") _ setup"

cd "$ROOT/Core"
COUCH_DB_URL="http://$HOST:5984/$DB" \
    DEVICE_A_PASSWORD="$(cat "$SECRETS/a")" \
    DEVICE_B_PASSWORD="$(cat "$SECRETS/b")" \
    swift run sync-acceptance

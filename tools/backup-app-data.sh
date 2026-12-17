#!/bin/bash
# Back up the app's on-device data onto this Mac.
#
#   tools/backup-app-data.sh                 # the bench iPad
#   tools/backup-app-data.sh <udid>          # another device
#
# Copies everything the app keeps: the shot database (shots, profiles, beans),
# the settings plist, and the frame journals. Read-only on the device. Lands in
# research/backups/<device>-<timestamp>/, gitignored like every capture: it is
# the owner's brewing history and stays on this Mac.
# tools/restore-app-data.sh puts a backup onto another device.
#
# The app may be running. The database is in WAL mode, so recent writes live in
# shots.sqlite-wal until SQLite folds them in; the -wal is copied alongside, and
# the check below opens a scratch copy so the backup stays exactly as pulled.
#
# ⚠️ A shot is filed only when it ends, so one still on the done screen is not
# in the database yet. Clear the done screen first.
# ⚠️ The device must be unlocked and paired.
set -euo pipefail

# Device IDs and hosts live in tools/local.env (git-ignored; see local.env.example).
[ -f "$(dirname "$0")/local.env" ] && . "$(dirname "$0")/local.env"
UDID="${1:-${EE_IPAD_UDID:?no device: pass a UDID or set EE_IPAD_UDID in tools/local.env}}"
BUNDLE="com.lumnoco.exactextract"
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
DEST="$ROOT/research/backups/${UDID:0:8}-$(date +%Y-%m-%d-%H%M%S)"
mkdir -p "$DEST/ExactExtract" "$DEST/journals"

pull() {   # <container path> <local destination>
  xcrun devicectl device copy from --quiet \
    --device "$UDID" \
    --domain-type appDataContainer \
    --domain-identifier "$BUNDLE" \
    --source "$1" \
    --destination "$2"
}

pull "Library/Application Support/ExactExtract" "$DEST/ExactExtract"
pull "Library/Preferences/$BUNDLE.plist" "$DEST/$BUNDLE.plist"
# A build from before 2026-09-27 has no journals directory; that is not a failure.
pull Documents/journals "$DEST/journals" || echo "no Documents/journals on the device"

DB="$DEST/ExactExtract/shots.sqlite"
[ -s "$DB" ] || { echo "FAIL: no shot database came back in $DEST" >&2; exit 1; }
# A CoreDevice error 7000 mid-copy leaves a 0-byte file, so an empty file means
# the copy failed.
EMPTY=$(find "$DEST" -type f -size 0 -not -name '*-shm')
[ -z "$EMPTY" ] || { echo "FAIL: truncated copy, rerun:" >&2; echo "$EMPTY" >&2; exit 1; }

# The check runs on a scratch copy: opening the database folds the -wal in, and
# the backup should stay byte-for-byte what the device had. The -shm is left
# behind because SQLite rebuilds it, and a stale one is the only way to confuse it.
CHECK="$(mktemp -d)"
cp "$DB" "$CHECK/"
[ ! -f "$DB-wal" ] || cp "$DB-wal" "$CHECK/"
INTEGRITY=$(sqlite3 "$CHECK/shots.sqlite" "PRAGMA integrity_check;")
COUNTS=$(sqlite3 "$CHECK/shots.sqlite" \
  "SELECT (SELECT count(*) FROM shot) || ' shots, ' || (SELECT count(*) FROM profile) || ' profiles, ' || (SELECT count(*) FROM bean) || ' beans';")
rm -rf "$CHECK"
[ "$INTEGRITY" = "ok" ] || { echo "FAIL: integrity_check: $INTEGRITY" >&2; exit 1; }

echo "backup in $DEST"
echo "database: integrity ok, $COUNTS"
echo "journals: $(find "$DEST/journals" -type f | wc -l | tr -d ' ') files"
du -sh "$DEST" | cut -f1 | sed 's/^/total: /'

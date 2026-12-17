#!/bin/bash
# Put a backup from tools/backup-app-data.sh onto a device.
#
#   tools/restore-app-data.sh <udid> <backup dir>
#
# For a fresh install only: install the app, do NOT open it, then run this.
# It refuses a device whose app already has data, for two reasons:
#   * it would replace that device's shots with the backup's, and
#   * once the app has run, the system caches its settings and can write its
#     own copy back over a restored plist, so the restore would half-apply.
# To redo a device: delete the app on it (that erases its data), reinstall,
# run this, then open the app.
#
# Settings are restored except the Bluetooth devices the app was paired with.
# Those are CoreBluetooth's per-device identifiers, so the source device's IDs
# point at nothing on the target; dropping them (and the first-run flag) sends
# the target through its own first-run pairing once.
#
# ⚠️ The device must be unlocked and paired.
set -euo pipefail

USAGE="usage: tools/restore-app-data.sh <udid> <backup dir>"
UDID="${1:?$USAGE}"
SRC="${2:?$USAGE}"
BUNDLE="com.lumnoco.exactextract"
PREFS="$BUNDLE.plist"

[ -s "$SRC/ExactExtract/shots.sqlite" ] || { echo "FAIL: no ExactExtract/shots.sqlite in $SRC" >&2; exit 1; }

container() {   # devicectl device <subcommand words> <options...> against the app's container.
                # No --quiet here: it also hides the file listing the guard below reads.
  local -a sub=()
  while [ $# -gt 0 ] && [[ "$1" != --* ]]; do sub+=("$1"); shift; done
  xcrun devicectl device "${sub[@]}" \
    --device "$UDID" \
    --domain-type appDataContainer \
    --domain-identifier "$BUNDLE" "$@"
}

LISTING="$(container info files 2>&1)" || {
  echo "FAIL: cannot read the app's container. Is it installed and the device unlocked?" >&2
  echo "$LISTING" >&2; exit 1; }
if grep -qE "shots\.sqlite|$PREFS" <<<"$LISTING"; then
  echo "REFUSED: the app on $UDID already has data (it was opened, or restored before)." >&2
  echo "Back it up first if it matters, delete the app, reinstall, and rerun before opening it." >&2
  exit 1
fi

STAGE="$(mktemp -d)"
mkdir -p "$STAGE/ExactExtract"

# Fold the -wal into the database here, so the device gets one self-contained
# file and no -wal/-shm pair that could belong to a different copy of it.
cp "$SRC/ExactExtract/shots.sqlite" "$STAGE/ExactExtract/"
[ ! -f "$SRC/ExactExtract/shots.sqlite-wal" ] || cp "$SRC/ExactExtract/shots.sqlite-wal" "$STAGE/ExactExtract/"
DB="$STAGE/ExactExtract/shots.sqlite"
sqlite3 "$DB" "PRAGMA wal_checkpoint(TRUNCATE);" >/dev/null
INTEGRITY=$(sqlite3 "$DB" "PRAGMA integrity_check;")
SHOTS=$(sqlite3 "$DB" "SELECT count(*) FROM shot;")
rm -f "$DB-wal" "$DB-shm"
[ "$INTEGRITY" = "ok" ] || { echo "FAIL: integrity_check: $INTEGRITY" >&2; exit 1; }

# PlistBuddy, not plutil: plutil reads the dot in "connection.x" as a key path
# and reports the key missing, so the IDs went across untouched.
cp "$SRC/$PREFS" "$STAGE/$PREFS"
PB=/usr/libexec/PlistBuddy
for key in machinePeripheralIdentifier machinePeripheralName \
           scalePeripheralIdentifier scalePeripheralName hasCompletedFirstRun; do
  if "$PB" -c "Print :connection.$key" "$STAGE/$PREFS" >/dev/null 2>&1; then
    "$PB" -c "Delete :connection.$key" "$STAGE/$PREFS"
  fi
done
if "$PB" -c Print "$STAGE/$PREFS" | grep -qE "Peripheral|hasCompletedFirstRun"; then
  echo "FAIL: the paired-device settings are still in the plist" >&2; exit 1
fi

container copy to --quiet --source "$STAGE/ExactExtract" --destination "Library/Application Support/ExactExtract"
container copy to --quiet --source "$STAGE/$PREFS" --destination "Library/Preferences/$PREFS"
if [ -d "$SRC/journals" ] && [ -n "$(ls -A "$SRC/journals")" ]; then
  container copy to --quiet --source "$SRC/journals" --destination Documents/journals
fi

# Read the database back and compare, so "copied" means the device has these bytes.
container copy from --quiet --source "Library/Application Support/ExactExtract/shots.sqlite" \
  --destination "$STAGE/readback.sqlite"
SENT=$(shasum -a 256 < "$DB" | cut -d' ' -f1)
BACK=$(shasum -a 256 < "$STAGE/readback.sqlite" | cut -d' ' -f1)
rm -rf "$STAGE"
[ "$SENT" = "$BACK" ] || { echo "FAIL: the database read back from the device differs" >&2; exit 1; }

echo "restored $SRC onto $UDID: $SHOTS shots, database read back identical"
echo "open the app; it will ask once which machine and scale to connect to"

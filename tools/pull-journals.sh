#!/bin/bash
# Pull the app's frame journals off the iPad (or iPhone) onto this Mac.
#
#   tools/pull-journals.sh                 # the bench iPad, into research/captures/
#   tools/pull-journals.sh <udid>          # another device
#
# The app writes one journal file per session to Documents/journals/ while the
# frame journal is on (Settings -> diagnostics). This copies that directory out
# of the app's container with devicectl, so a bench session needs no AirDrop
# and no "export right after the event" race: the files hold the whole session,
# not a 600-entry window.
#
# Read-only on the device. Lands in research/captures/ipad-journals-<today>/,
# which is gitignored like every capture.
#
# ⚠️ The device must be unlocked and paired, and the build on it must be one that
# writes journals to disk (anything from 2026-09-27 on). An older build has no
# Documents/journals/ and devicectl says the path does not exist.
set -euo pipefail

# Device IDs and hosts live in tools/local.env (git-ignored; see local.env.example).
[ -f "$(dirname "$0")/local.env" ] && . "$(dirname "$0")/local.env"
UDID="${1:-${EE_IPAD_UDID:?no device: pass a UDID or set EE_IPAD_UDID in tools/local.env}}"
BUNDLE="com.lumnoco.exactextract"
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
DEST="$ROOT/research/captures/ipad-journals-$(date -u +%Y-%m-%d)"
mkdir -p "$DEST"

xcrun devicectl device copy from \
  --device "$UDID" \
  --domain-type appDataContainer \
  --domain-identifier "$BUNDLE" \
  --source Documents/journals \
  --destination "$DEST"

echo "journals in $DEST:"
ls -la "$DEST"

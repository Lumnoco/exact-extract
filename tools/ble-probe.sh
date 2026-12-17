#!/bin/bash
# Run the BLE probe against real hardware.
#
# Why this wrapper exists, rather than `swift run ble-probe`:
#
#   macOS attributes Bluetooth access to the *responsible* process. Launched
#   from a shell, that is the shell — which has no NSBluetoothAlwaysUsageDescription
#   — and the kernel SIGABRTs the process before main() runs. Embedding the
#   plist in the binary's __TEXT,__info_plist section is not enough; neither is
#   running the inner binary of a bundle directly. Only a LaunchServices launch
#   (`open`) makes the .app its own responsible process, at which point its
#   Info.plist is honoured.
#
#   So: build the executable, wrap it in a minimal .app, ad-hoc sign it, launch
#   it with `open -W`, and read the output back out of a log file, because
#   LaunchServices gives it no usable stdout.
#
# Usage:  tools/ble-probe.sh [--profile bookoo|lita] [--scan N] [--listen N] [--write HEX]

set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
CORE="$ROOT/Core"
APP="$CORE/.build/BLEProbe.app"
LOG="$(mktemp -t ble-probe)"
trap 'rm -f "$LOG"' EXIT

echo "building…"
swift build --package-path "$CORE" --product ble-probe >/dev/null

BIN="$(swift build --package-path "$CORE" --product ble-probe --show-bin-path)/ble-probe"

rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS"
cp "$CORE/Sources/BLEProbe/Info.plist" "$APP/Contents/Info.plist"
cp "$BIN" "$APP/Contents/MacOS/ble-probe"
codesign -f -s - "$APP" 2>/dev/null

# `open -W` waits for exit but discards stdout and the exit status, so the probe
# writes both to --log and marks the end with "EXIT <n>".
open -W "$APP" --args "$@" --log "$LOG"

cat "$LOG"

status="$(sed -n 's/^EXIT \([0-9]*\)$/\1/p' "$LOG" | tail -1)"
if [ -z "$status" ]; then
  echo "ble-probe produced no EXIT marker — it was killed before finishing." >&2
  exit 70
fi
exit "$status"

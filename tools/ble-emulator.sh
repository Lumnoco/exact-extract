#!/bin/bash
# Advertise the emulated Lita over the air, so the iPhone app can connect to a
# machine that does not exist.
#
# Why this wrapper exists, rather than `swift run ble-emulator`: exactly the
# reason tools/ble-probe.sh exists. macOS attributes Bluetooth access to the
# *responsible* process. Launched from a shell that is the shell, which has no
# NSBluetoothAlwaysUsageDescription, and the kernel SIGABRTs the process before
# main() runs. Only a LaunchServices launch (`open`) makes the .app its own
# responsible process, at which point its Info.plist is honoured.
#
# The app scans by name prefix, not by service UUID, so the emulator
# advertises as WDG_Data_EMU and nothing else. Point the app's scan at it and it
# will connect, discover both notify characteristics, and start polling.
#
# One radio advertises one name, so this hosts one device. To drive machine,
# grinder and scale together, use EmulatorBench in process — that is what it is
# for.
#
# FIRST RUN: macOS raises a one-time Bluetooth permission prompt for this
# bundle id. Until it is answered the radio sits at state `unknown` and the
# emulator advertises nothing — it does not fail, it just never starts. Click
# Allow, or find it later under System Settings > Privacy & Security >
# Bluetooth. The emulator says so after four seconds if it is still waiting.
#
# Usage:  tools/ble-emulator.sh [--scenario PATH] [--seconds N]

set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
CORE="$ROOT/Core"
APP="$CORE/.build/BLEEmulator.app"
LOG="$(mktemp -t ble-emulator)"
trap 'rm -f "$LOG"' EXIT

SCENARIO="$ROOT/scenarios/single-shot.json"
ARGS=()
while [ $# -gt 0 ]; do
  case "$1" in
    --scenario) SCENARIO="$2"; shift 2 ;;
    *) ARGS+=("$1"); shift ;;
  esac
done

echo "building…"
swift build --package-path "$CORE" --product ble-emulator >/dev/null

BIN="$(swift build --package-path "$CORE" --product ble-emulator --show-bin-path)/ble-emulator"

rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS"
cp "$CORE/Sources/BLEEmulator/Info.plist" "$APP/Contents/Info.plist"
cp "$BIN" "$APP/Contents/MacOS/ble-emulator"
codesign -f -s - "$APP" 2>/dev/null

# `open -W` waits for exit but discards stdout and the exit status, so the
# emulator writes both to --log and marks the end with "EXIT <n>".
open -W "$APP" --args --scenario "$SCENARIO" ${ARGS+"${ARGS[@]}"} --log "$LOG"

cat "$LOG"

status="$(sed -n 's/^EXIT \([0-9]*\)$/\1/p' "$LOG" | tail -1)"
if [ -z "$status" ]; then
  echo "ble-emulator produced no EXIT marker — it was killed before finishing." >&2
  exit 70
fi
exit "$status"

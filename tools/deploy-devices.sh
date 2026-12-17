#!/usr/bin/env bash
#
# Fresh signing profile, fresh build, installed and launched on every
# connected physical iPhone/iPad.
#
#   ./tools/deploy-devices.sh                 # every paired device that is reachable
#   ./tools/deploy-devices.sh <udid> [<udid>] # just these
#
# ## Why it throws the old profile away first
#
# The team is a free personal team, so the development profile lasts 7 days
# and then the app stops opening. Xcode reuses a cached profile until it has
# expired, and a reinstall with that cached copy does NOT extend the clock.
# Moving the cached profile for this bundle id aside makes Xcode
# (`-allowProvisioningUpdates`) request a new one, so each run starts a fresh
# 7 days. Old profiles go to the Trash, not `rm`, so this can be undone.
#
# Needs: the Mac signed in to the Apple account in Xcode ▸ Settings ▸
# Accounts, the devices unlocked, Developer Mode on, and the developer app
# trusted on each device (Settings ▸ General ▸ VPN & Device Management).

set -uo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$REPO_ROOT"

BUNDLE_ID="com.lumnoco.exactextract"
# Your Apple Developer Team ID lives in tools/local.env (git-ignored; see
# local.env.example), so a fork signs with its own team.
[ -f "$REPO_ROOT/tools/local.env" ] && . "$REPO_ROOT/tools/local.env"
TEAM_ID="${EE_TEAM_ID:?set EE_TEAM_ID in tools/local.env}"
PROJECT="App/ExactExtract.xcodeproj"
SCHEME="ExactExtract"
DERIVED="$HOME/Library/Developer/Xcode/DerivedData/ExactExtract-devices"
LOG_DIR="${TMPDIR:-/tmp}/exactextract-deploy-$(date +%Y%m%d-%H%M%S)"
mkdir -p "$LOG_DIR"

say()  { printf '\n==> %s\n' "$*"; }
fail() { printf '\n✗ %s\n' "$*" >&2; }

# ---------------------------------------------------------------- devices
if [ $# -gt 0 ]; then
  DEVICES=("$@")
else
  # Physical devices that devicectl can talk to right now. "unavailable" rows
  # are filtered out: that is a device that is off, asleep away from the Mac,
  # or has Developer Mode off.
  DEVICES=()
  while IFS= read -r udid; do DEVICES+=("$udid"); done < <(
    xcrun devicectl list devices 2>/dev/null \
      | grep ' physical' | grep -v 'unavailable' | grep 'available' \
      | grep -oE '[0-9A-F]{8}-[0-9A-F]{16}'
  )
  xcrun devicectl list devices 2>/dev/null | grep ' physical' | grep 'unavailable' \
    | sed 's/^/   skipped (unreachable): /'
fi

if [ ${#DEVICES[@]} -eq 0 ]; then
  fail "No reachable iPhone or iPad. Plug it in or put it on the same Wi-Fi, unlock it, and run again."
  exit 1
fi

name_of() {
  xcrun devicectl list devices 2>/dev/null | grep "$1" | awk -F'  +' '{print $1}'
}

say "Devices: ${#DEVICES[@]}"
for d in "${DEVICES[@]}"; do echo "   $(name_of "$d")  ($d)"; done

# ------------------------------------------------- retire cached profiles
say "Retiring the cached signing profile so Xcode issues a new one"
TRASH="$HOME/.Trash/exactextract-profiles-$(date +%Y%m%d-%H%M%S)"
moved=0
for dir in "$HOME/Library/Developer/Xcode/UserData/Provisioning Profiles" \
           "$HOME/Library/MobileDevice/Provisioning Profiles"; do
  [ -d "$dir" ] || continue
  for p in "$dir"/*.mobileprovision; do
    [ -e "$p" ] || continue
    appid=$(security cms -D -i "$p" 2>/dev/null \
      | plutil -extract Entitlements.application-identifier raw - 2>/dev/null)
    if [ "$appid" = "$TEAM_ID.$BUNDLE_ID" ]; then
      mkdir -p "$TRASH"
      mv "$p" "$TRASH/"
      moved=$((moved + 1))
    fi
  done
done
echo "   moved $moved old profile(s) to the Trash"

# ------------------------------------------------ build, install, launch
ok=()
bad=()
for udid in "${DEVICES[@]}"; do
  dname="$(name_of "$udid")"
  say "[$dname] building (log: $LOG_DIR/build-$udid.log)"
  if ! xcodebuild build -project "$PROJECT" -scheme "$SCHEME" \
        -destination "id=$udid" -derivedDataPath "$DERIVED" \
        -allowProvisioningUpdates -allowProvisioningDeviceRegistration \
        > "$LOG_DIR/build-$udid.log" 2>&1; then
    fail "[$dname] build failed. The errors:"
    grep -E 'error:|Signing|provisioning' "$LOG_DIR/build-$udid.log" | sort -u | head -15 >&2
    if grep -q 'needs to be unlocked' "$LOG_DIR/build-$udid.log"; then
      echo "   → Unlock the device, keep it awake, and run again." >&2
      bad+=("$dname: locked, not built")
      continue
    fi
    bad+=("$dname: build failed")
    continue
  fi

  APP="$DERIVED/Build/Products/Debug-iphoneos/ExactExtract.app"
  expiry=$(security cms -D -i "$APP/embedded.mobileprovision" 2>/dev/null \
    | plutil -extract ExpirationDate raw - 2>/dev/null)
  echo "   signed; profile expires ${expiry:-unknown}"

  say "[$dname] installing"
  if ! xcrun devicectl device install app --device "$udid" "$APP" \
        > "$LOG_DIR/install-$udid.log" 2>&1; then
    fail "[$dname] install failed:"
    grep -iE 'error|reason' "$LOG_DIR/install-$udid.log" | head -8 >&2
    bad+=("$dname: install failed")
    continue
  fi

  say "[$dname] launching"
  if ! xcrun devicectl device process launch --device "$udid" \
        --terminate-existing "$BUNDLE_ID" > "$LOG_DIR/launch-$udid.log" 2>&1; then
    fail "[$dname] launch refused:"
    grep -iE 'error|reason|locked' "$LOG_DIR/launch-$udid.log" | head -8 >&2
    if grep -q 'FBSOpenApplicationServiceErrorDomain' "$LOG_DIR/launch-$udid.log"; then
      echo "   → On the device: Settings ▸ General ▸ VPN & Device Management ▸ Developer App ▸ Trust, then run again." >&2
    fi
    if grep -qi 'locked' "$LOG_DIR/launch-$udid.log"; then
      echo "   → Unlock the device and run again." >&2
    fi
    bad+=("$dname: installed, launch refused")
    continue
  fi

  sleep 2
  if xcrun devicectl device info processes --device "$udid" 2>/dev/null | grep -qi 'ExactExtract'; then
    ok+=("$dname: running (profile expires ${expiry:-unknown})")
  else
    bad+=("$dname: launched but not seen running")
  fi
done

# ---------------------------------------------------------------- summary
say "Summary"
for line in ${ok[@]+"${ok[@]}"};   do echo "   ✓ $line"; done
for line in ${bad[@]+"${bad[@]}"}; do echo "   ✗ $line"; done
echo "   logs: $LOG_DIR"
[ ${#bad[@]} -eq 0 ]

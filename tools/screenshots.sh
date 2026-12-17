#!/usr/bin/env bash
#
# Take the acceptance screenshots for a layout change.
#
#   ./tools/screenshots.sh                     # iPad Pro 13-inch, all four
#   ./tools/screenshots.sh "iPhone 17 Pro"     # the phone floor
#
# Produces, in a directory printed at the end, one PNG per orientation and
# appearance: <device>-landscape-light, -landscape-dark, -portrait-light,
# -portrait-dark.
#
# ## Why this is not four `simctl io screenshot` calls
#
# Because `simctl` cannot rotate a simulator, and nothing else available here
# can either — Simulator.app's own Cmd-arrow needs Accessibility permission for
# whatever sends the keystroke, and the simulator panel crash-looped on Xcode
# 27.0 beta. So the rotation is asked for from inside the running app by
# `ScreenshotHarness`, which is hosted by the app and needs no permission at
# all. Read that file before changing this one; the two are one tool.
#
# ⚠️ The harness renders the app's own window. Anything outside it — status
# bar, home indicator, a system alert on top — is not in the picture.

set -uo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$REPO_ROOT"

DEVICE_NAME="${1:-iPad Pro 13-inch (M4)}"
BUNDLE_ID="com.lumnoco.exactextract"
OUT="$(mktemp -d "${TMPDIR:-/tmp}/exact-extract-shots.XXXXXX")"
DERIVED="$OUT/DerivedData"

udid=$(xcrun simctl list devices available -j \
  | jq -r --arg name "$DEVICE_NAME" \
      '[.devices[][] | select(.name == $name)][0].udid')
if [ -z "$udid" ] || [ "$udid" = "null" ]; then
  echo "no simulator named '$DEVICE_NAME'" >&2
  exit 1
fi
echo "device: $DEVICE_NAME ($udid)"

# ⚠️ A wedged simulator is the normal failure on this toolchain, and it does not
# announce itself: `install` and `launch` simply hang forever. Both iPads once
# sat in `Booting` until everything was shut down. So settle the devices that
# are in the way, then boot exactly the one we want — and never trust a
# `simctl` exit status read through a pipe (`| tail` gives you tail's status).
#
# ⚠️ Never `simctl shutdown all`. Other sessions run tests on this Mac at the
# same time, and shutting down a simulator mid-run kills their test host
# ("Test crashed with signal term before establishing connection"): it failed
# three verify-local runs in one morning. A healthy booted simulator belongs to
# somebody; leave it alone. Only these get shut down:
#   · anything stuck in Booting / Shutting Down — the actual wedge;
#   · the iPad Pro 13-inch (M5), which is broken on Xcode 27 beta and wedges
#     every other iPad while it is up;
#   · our own device, if it is booted but does not finish booting in time.
xcrun simctl list devices -j | jq -r '.devices[][]
    | select(.state == "Booting" or .state == "Shutting Down"
             or (.state == "Booted" and .name == "iPad Pro 13-inch (M5)"))
    | .udid' \
  | while read -r stuck; do
      [ -n "$stuck" ] && xcrun simctl shutdown "$stuck" >/dev/null 2>&1
    done
state=$(xcrun simctl list devices -j | jq -r --arg u "$udid" '.devices[][] | select(.udid == $u) | .state')
if [ "$state" = "Booted" ] && ! timeout 60 xcrun simctl bootstatus "$udid" >/dev/null 2>&1; then
  # Ours, booted but not answering: a wedge on the one device we may touch.
  xcrun simctl shutdown "$udid" >/dev/null 2>&1
  state=Shutdown
fi
if [ "$state" != "Booted" ] && ! timeout 180 xcrun simctl boot "$udid"; then
  echo "could not boot $DEVICE_NAME — 'xcrun simctl shutdown $udid' and retry;" >&2
  echo "'shutdown all' also works, but kills other sessions' test runs" >&2
  exit 1
fi
timeout 180 xcrun simctl bootstatus "$udid" -b >/dev/null 2>&1

# The harness writes inside the app's own container — the only place the test
# process may write — and this script reads them back out afterwards.
CONTAINER_PATH="Documents/screenshots"

# Turn the harness on, via the SIMULATOR's environment rather than xcodebuild's.
#
# ⚠️ `TEST_RUNNER_FOO=bar` on the xcodebuild line does not work here, and fails
# silently: that prefix is for a UI-test *runner* process, and these are unit
# tests hosted by the app itself, so the variable never reaches them. The run
# then reports "1 test in 1 suite passed" having captured nothing, which is why
# the skip-check below exists. `launchctl setenv` on the booted device is
# inherited by everything launched on it afterwards, the test host included.
xcrun simctl spawn "$udid" launchctl setenv EXACT_EXTRACT_SCREENSHOTS 1 >/dev/null 2>&1
trap 'xcrun simctl spawn "$udid" launchctl unsetenv EXACT_EXTRACT_SCREENSHOTS >/dev/null 2>&1' EXIT

echo "building…"
if ! xcodebuild test \
  -project App/ExactExtract.xcodeproj \
  -scheme ExactExtract \
  -destination "id=$udid" \
  -derivedDataPath "$DERIVED" \
  -only-testing:ExactExtractTests/ScreenshotHarness \
  CODE_SIGNING_ALLOWED=NO \
  > "$OUT/xcodebuild.txt" 2>&1
then
  grep -E '✘|error:|Testing failed' "$OUT/xcodebuild.txt" | head -20
  echo "full log: $OUT/xcodebuild.txt" >&2
  exit 1
fi

# ⚠️ `-only-testing` with an identifier that matches nothing prints
# "Test run with 0 tests" and exits 0. Green is not enough; check it ran.
if grep -q "Test run with 0 tests" "$OUT/xcodebuild.txt"; then
  echo "the harness did not run — check the -only-testing identifier" >&2
  echo "full log: $OUT/xcodebuild.txt" >&2
  exit 1
fi
# And skipped is not run either: the suite disables itself when the flag does
# not reach the test process, which is a silent no-op without this.
if grep -qE 'screenshot capture not requested' "$OUT/xcodebuild.txt"; then
  echo "the harness skipped itself — EXACT_EXTRACT_SCREENSHOTS did not reach the app" >&2
  echo "full log: $OUT/xcodebuild.txt" >&2
  exit 1
fi

data_dir=$(xcrun simctl get_app_container "$udid" "$BUNDLE_ID" data 2>/dev/null)
shots="$data_dir/$CONTAINER_PATH"
if [ ! -d "$shots" ] || [ -z "$(ls -A "$shots" 2>/dev/null)" ]; then
  echo "the harness ran but wrote nothing to $shots" >&2
  echo "full log: $OUT/xcodebuild.txt" >&2
  exit 1
fi

cp "$shots"/*.png "$OUT/"
rm -f "$shots"/*.png
echo
echo "screenshots:"
for f in "$OUT"/*.png; do
  printf '  %s  (%s)\n' "$f" "$(sips -g pixelWidth -g pixelHeight "$f" \
    | awk '/pixel/ {printf "%s ", $2}')"
done

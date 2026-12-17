#!/usr/bin/env bash
#
# Run what CI runs, locally.
#
# GitHub Actions stopped running after `Merge the test-baseline fix` — the free plan's
# minutes are exhausted and the job never starts (it fails in 7-13s with a
# billing message, which looks like a test failure in the run list and is not
# one). Until the quota resets, this is the only thing standing between a merge
# and an unverified `main`.
#
# Every step below is transcribed from .github/workflows/ci.yml, in its order,
# with its commands and its destinations. When that file changes, change this
# one; `--list` prints the steps so the two can be compared without reading
# both in full.
#
#   ./tools/verify-local.sh            # day to day: reuses this checkout's build
#   ./tools/verify-local.sh --fresh    # before a merge: clean build, plus the device build
#   ./tools/verify-local.sh --list     # what it would run
#   ./tools/verify-local.sh --quick    # skip the xcodebuild steps
#
# Output (logs only) goes to a temp directory that is printed at the end. Log
# directories older than a week are pruned at the start of each run. The suites are teed rather than piped: truncating them is the exact
# mistake CI exists to prevent, and `swift test | tail` has burned this project
# before.

set -uo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$REPO_ROOT"

OUT="$(mktemp -d "${TMPDIR:-/tmp}/exact-extract-verify.XXXXXX")"
# Where xcodebuild puts its build products.
#
# ci.yml passes no -derivedDataPath because a hosted runner starts clean. This
# machine does not: the SHARED DerivedData accumulates a directory per checkout,
# and a stale ExactExtractCore in it makes `xcodebuild test` fail with
# "type 'X' has no member 'Y'" on source that is perfectly fine — while
# `xcodebuild build` passes. So never the shared one.
#
# Day to day: one directory per checkout, kept between runs, so the app is not
# recompiled from nothing every time (that was ~8 of a run's ~13 minutes; the
# tests themselves take seconds). Nothing from another checkout or another
# session can get in. If that error ever shows up anyway, rerun with --fresh.
#
# --fresh: a new, empty directory inside this run's output, deleted at the end.
# This is the cold path: a flake fix is only proven here, and it is the run to
# gate a merge on.
CACHE_ROOT="${HOME}/Library/Caches/exact-extract-verify"
CHECKOUT_KEY="$(printf '%s' "$REPO_ROOT" | shasum | cut -c1-12)"
QUICK=0
FRESH=0
declare -a RESULTS=()
FAILED=0

for arg in "$@"; do
  case "$arg" in
    --quick) QUICK=1 ;;
    --fresh) FRESH=1 ;;
    --list)
      cat <<'LIST'
Steps, in CI's order (.github/workflows/ci.yml):
  1  toolchain versions                xcodebuild -version; swift --version
  2  Swift tests                       cd Core && swift test
  3  Python tests                      python3 -m unittest discover -s tools -p 'test_*.py' -t .
  4  Assert the test counts            tools/check_test_counts.py --swift … --python …
  5  iOS app build                     xcodebuild build -destination 'generic/platform=iOS'
  6  iOS app tests                     xcodebuild test -destination "id=<booted udid>"
  7  Assert the app test count         tools/check_test_counts.py --app …
  8  BLEProbe builds                   cd Core && swift build --target BLEProbe
5 runs only with --fresh (it is a second full compile, for a real device).
--quick skips 5, 6 and 7.
LIST
      exit 0 ;;
    *) echo "unknown argument: $arg (try --list)" >&2; exit 2 ;;
  esac
done

if [ "$FRESH" = 1 ]; then
  DERIVED="$OUT/DerivedData"
else
  DERIVED="$CACHE_ROOT/$CHECKOUT_KEY/DerivedData"
  mkdir -p "$DERIVED"
  # Recorded so the pruning below can tell when the checkout is gone.
  printf '%s\n' "$REPO_ROOT" > "$CACHE_ROOT/$CHECKOUT_KEY/checkout"
fi

# Housekeeping, so neither kind of leftover piles up (20 old runs had reached
# 407 MB). Logs: kept a week, long enough to quote from. Build caches: dropped
# once their checkout no longer exists, since branch checkouts made for
# verification come and go.
find "${TMPDIR:-/tmp}" -maxdepth 1 -name 'exact-extract-verify.*' -type d \
  -mtime +7 -exec rm -rf {} + 2>/dev/null
for marker in "$CACHE_ROOT"/*/checkout; do
  [ -f "$marker" ] || continue
  [ -d "$(cat "$marker")" ] || rm -rf "$(dirname "$marker")"
done

step() {
  local number="$1" name="$2"; shift 2
  printf '\n\033[1m── %s  %s\033[0m\n' "$number" "$name"
  if "$@"; then
    RESULTS+=("PASS  $number  $name")
    printf '\033[32m   ok\033[0m\n'
  else
    RESULTS+=("FAIL  $number  $name")
    FAILED=1
    printf '\033[31m   FAILED\033[0m\n'
  fi
}

skip() {
  RESULTS+=("SKIP  $1  $2")
  printf '\n\033[2m── %s  %s (skipped)\033[0m\n' "$1" "$2"
}

# 1 ---------------------------------------------------------------------------
toolchain() {
  xcodebuild -version
  swift --version
}

# 2 --- teed, never piped into a consumer that could truncate it ---------------
swift_tests() {
  ( cd Core && set -o pipefail && swift test 2>&1 | tee "$OUT/swift-tests.txt" )
}

# The firmware emulator needs `unicorn`, which the system python cannot
# have -- Homebrew's is externally managed (PEP 668). If a project venv exists,
# prefer it, so those tests actually RUN here instead of skipping. Absent one,
# everything still works: the emulator tests skip-not-fail, and `Ran N tests`
# counts skips, so step 4's exact total is the same either way.
#   python3 -m venv .venv --system-site-packages && .venv/bin/pip install -r requirements.txt
PY=python3
[ -x .venv/bin/python3 ] && PY=.venv/bin/python3

# 3 --- from the repo root; from Core/ this fails with "Start directory is not
#       importable", which does not sound like a working-directory problem -----
python_tests() {
  set -o pipefail
  "$PY" -m unittest discover -s tools -p 'test_*.py' -t . 2>&1 \
    | tee "$OUT/python-tests.txt"
}

# 4 --- the step that makes 2 and 3 mean anything ------------------------------
#       Both suites exit 0 while having run a fraction of their tests: `swift
#       test` prints one summary per target and a target that stops being
#       discovered takes its tests with it and still looks green.
assert_counts() {
  python3 tools/check_test_counts.py \
    --swift "$OUT/swift-tests.txt" \
    --python "$OUT/python-tests.txt"
}

# 5 --- a DEVICE build, matching CI. Not 'generic/platform=iOS Simulator' ------
app_build() {
  xcodebuild build \
    -project App/ExactExtract.xcodeproj \
    -scheme ExactExtract \
    -destination 'generic/platform=iOS' \
    -derivedDataPath "$DERIVED" \
    CODE_SIGNING_ALLOWED=NO \
    > "$OUT/app-build.txt" 2>&1 \
    || { tail -40 "$OUT/app-build.txt"; return 1; }
}

# 6 --- by udid, never by name: `-destination 'name=iPhone 17'` waits for a
#       device that may not be booted and then fails to bootstrap the test
#       runner, which reads like an app crash and is not one ------------------
app_tests() {
  local udid rt
  # Prefer an iPhone on the runtime matching the installed simulator SDK. After
  # Xcode auto-updated to 27.2, every iOS 27.0 simulator still listed as
  # available but failed with "runtime path not found", and the first iPhone in
  # the list was one of them (2026-10-31). Falls back to any iPhone.
  rt="com.apple.CoreSimulator.SimRuntime.iOS-$(xcrun --sdk iphonesimulator --show-sdk-version | tr . -)"
  udid=$(xcrun simctl list devices available -j \
    | jq -r --arg rt "$rt" \
      '([.devices[$rt][]? | select(.name | test("iPhone"))] + [.devices[][] | select(.name | test("iPhone"))])[0].udid')
  if [ -z "$udid" ] || [ "$udid" = "null" ]; then
    echo "no iPhone simulator available" >&2
    return 1
  fi
  echo "Using simulator $udid"
  xcrun simctl boot "$udid" 2>/dev/null || true
  xcodebuild test \
    -project App/ExactExtract.xcodeproj \
    -scheme ExactExtract \
    -destination "id=$udid" \
    -derivedDataPath "$DERIVED" \
    CODE_SIGNING_ALLOWED=NO \
    > "$OUT/app-tests.txt" 2>&1 \
    || { grep -E '✘|error:' "$OUT/app-tests.txt" | head -20; return 1; }
  grep -E 'Test run with' "$OUT/app-tests.txt" | tail -1
}

# 7 --- the step that makes 6 mean anything, same reasoning as step 4: an
#       `-only-testing:` filter matching nothing prints "Test run with 0 tests
#       in 1 suite passed" and `xcodebuild test` exits 0. Must run
#       after app_tests, since that is what produces app-tests.txt -----------
assert_app_counts() {
  python3 tools/check_test_counts.py --app "$OUT/app-tests.txt"
}

# 8 --- cannot be run here, but must keep compiling: it is the only tool that
#       talks to a real radio, and finding out it does not build on the morning
#       of a capture session would be expensive ------------------------------
bleprobe_builds() {
  ( cd Core && swift build --target BLEProbe )
}

printf '\033[1mLocal CI parity — %s\033[0m\n' "$(git rev-parse --short HEAD)"
echo "output: $OUT"

step 1 "toolchain versions"     toolchain
step 2 "Swift tests"            swift_tests
step 3 "Python tests"           python_tests
step 4 "Assert the test counts" assert_counts
if [ "$QUICK" = 1 ]; then
  skip 5 "iOS app build"
  skip 6 "iOS app tests"
  skip 7 "Assert the app test count"
else
  if [ "$FRESH" = 1 ]; then
    step 5 "iOS app build"      app_build
  else
    skip 5 "iOS app build (device; runs with --fresh)"
  fi
  step 6 "iOS app tests"        app_tests
  step 7 "Assert the app test count" assert_app_counts
fi
step 8 "BLEProbe builds"        bleprobe_builds

printf '\n\033[1m── summary\033[0m\n'
for line in "${RESULTS[@]}"; do
  case "$line" in
    PASS*) printf '\033[32m%s\033[0m\n' "$line" ;;
    FAIL*) printf '\033[31m%s\033[0m\n' "$line" ;;
    *)     printf '\033[2m%s\033[0m\n'  "$line" ;;
  esac
done

# The cold build products are only for this run; the logs are what is kept.
[ "$FRESH" = 1 ] && rm -rf "$DERIVED"

# What a green run here does NOT license anyone to claim. Printed every time,
# because the whole risk of standing in for CI is quietly believing you have
# replaced it.
cat <<'CAVEAT'

This is not CI. Even all-green, it does not prove:
  · the RELEASED toolchain. CI runs the newest released Xcode; this ran a beta
    (Swift 6.4). A package declaring swift-tools-version 6.2 building here is
    not evidence it builds there.
  · a CLEAN CHECKOUT. Without --fresh, the app build is reused from this
    checkout's last run. With it, DerivedData is fresh, but this still carries
    Core/.build and a simulator with state in it — see the test UserDefaults fix, where a stray
    simulator preference failed two unrelated tests.
  · anyone else's machine.
CAVEAT

if [ "$FAILED" = 1 ]; then
  printf '\n\033[31mFAILED — output kept in %s\033[0m\n' "$OUT"
  exit 1
fi
printf '\n\033[32mAll steps passed.\033[0m  Output in %s\n' "$OUT"

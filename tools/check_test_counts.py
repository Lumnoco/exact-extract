#!/usr/bin/env python3
"""Assert the test suites ran in full, not merely that they exited zero.

Why this exists
-------------------------

``swift test`` prints **one run summary per test target** — three of them, for
transport, store and core — and exits 0 for all of them together. Reading only
the last is how a 601-test suite reports as 178 and looks like a catastrophic
regression that is not there. That has cost real time more than once, and
piping the run through ``tail`` guarantees it.

The subtler failure is a test target that stops being discovered: it
contributes zero tests, the remaining targets still pass, and the run is green
with an entire target silently gone. **The exact total catches that**, because
the missing target's tests are missing from the sum. The reconnect-counter fix found a test that
had been red on ``main`` for an unknown length of time while the session notes
recorded the suite as green — this is the machine that stops that being
possible.

⚠️ **The number of run summaries is deliberately NOT asserted.** An earlier
version required exactly one summary per test target and called that the
load-bearing check. It was neither: the exact total already catches a vanished
target, and the summary count is *toolchain-dependent* — Swift 6.4 locally
prints one run per target (3), while the CI runner's 6.3.3 merges them into a
single run of the same 621 tests. Asserting it failed a perfectly green suite
on every CI run until this was fixed.

The baseline is exact on purpose
--------------------------------

A count that may drift upwards without anyone saying so is a count nobody is
reading. Adding tests means editing ``test-baseline.json`` in the same commit,
which is the same discipline the golden vectors already impose: changing the
expected value is a deliberate act that shows up in a diff, rather than
something that happens quietly. The error message carries the number to write.
"""

from __future__ import annotations

import argparse
import json
import re
import sys
from pathlib import Path

DEFAULT_BASELINE = Path(__file__).with_name("test-baseline.json")

# `swift test` (swift-testing): "Test run with 601 tests in 22 suites passed
# after 0.6 seconds." The verb at the end is what distinguishes a pass from a
# failure, and both are parsed — a run that failed must not be counted as one
# that happened.
SWIFT_RUN = re.compile(
    r"Test run with (?P<tests>\d+) tests? in \d+ suites? (?P<verdict>passed|failed)"
)

# `python3 -m unittest`: "Ran 278 tests in 0.074s" then "OK" or "FAILED (...)".
PYTHON_RAN = re.compile(r"^Ran (?P<tests>\d+) tests? in ", re.MULTILINE)
PYTHON_OK = re.compile(r"^OK(?:\s|$)", re.MULTILINE)

# The app target (`xcodebuild test` on ExactExtractTests) is also swift-testing,
# so it prints the identical "Test run with N tests in M suites passed/failed"
# summary as `swift test` — reuse SWIFT_RUN/parse_swift for it. What is
# different is the failure this guards against: an `-only-testing:` filter
# whose identifier matches nothing prints "Test run with 0 tests in 1 suite
# passed after 0.002 seconds" and `xcodebuild test` exits 0. A suite that
# silently stops being discovered in a real run looks identical, and nothing
# but the exact total catches either one.


class CheckFailed(Exception):
    """A baseline was not met. The message is written for a human in a log."""


def parse_swift(output: str) -> tuple[list[int], list[int]]:
    """Return (tests per passing run, tests per failing run), in order."""
    passed: list[int] = []
    failed: list[int] = []
    for match in SWIFT_RUN.finditer(output):
        count = int(match.group("tests"))
        if match.group("verdict") == "passed":
            passed.append(count)
        else:
            failed.append(count)
    return passed, failed


def check_swift(output: str, expected_total: int) -> str:
    passed, failed = parse_swift(output)

    if failed:
        raise CheckFailed(
            f"{len(failed)} Swift test run(s) failed. "
            "The run summaries are above; look for the '✘' lines, not the last "
            "summary."
        )

    if not passed:
        raise CheckFailed(
            "No Swift run summary found at all. Either the build failed before "
            "any test ran, or the output was truncated — never pipe `swift "
            "test` through `tail`, it drops the earlier targets' summaries."
        )

    total = sum(passed)
    if total != expected_total:
        direction = "dropped" if total < expected_total else "grew"
        raise CheckFailed(
            f"Swift test count {direction}: expected {expected_total}, ran "
            f"{total} ({' + '.join(str(count) for count in passed)}). "
            + (
                "Tests have gone missing."
                if total < expected_total
                else f"If that is intended, set `swift.total_tests` to {total}."
            )
        )

    return f"Swift: {total} tests across {len(passed)} run(s) ({' + '.join(str(c) for c in passed)})"


def check_app(output: str, expected_total: int) -> str:
    """Same shape as check_swift, against the app target's own baseline.

    Kept as a separate function (rather than a shared helper with a label
    argument) so its messages can name the failure mode this exists for: a
    `-only-testing:` filter that matches nothing, which is indistinguishable
    from a genuinely vanished suite without this exact-total check.
    """
    passed, failed = parse_swift(output)

    if failed:
        raise CheckFailed(
            f"{len(failed)} app test run(s) failed. "
            "The run summaries are above; look for the '✘' lines, not the last "
            "summary."
        )

    if not passed:
        raise CheckFailed(
            "No app test run summary found at all. Either the build failed "
            "before any test ran, or the output was truncated — never pipe "
            "`xcodebuild test` through `tail`."
        )

    total = sum(passed)
    if total != expected_total:
        direction = "dropped" if total < expected_total else "grew"
        raise CheckFailed(
            f"App test count {direction}: expected {expected_total}, ran "
            f"{total} ({' + '.join(str(count) for count in passed)}). "
            + (
                "Tests have gone missing — this is exactly what an "
                "`-only-testing:` filter that silently matches nothing looks "
                "like: `xcodebuild test` exits 0 and prints 'Test run with 0 "
                "tests in 1 suite passed'."
                if total < expected_total
                else f"If that is intended, set `app.total_tests` to {total}."
            )
        )

    return f"App: {total} tests across {len(passed)} run(s) ({' + '.join(str(c) for c in passed)})"


def check_python(output: str, expected_total: int) -> str:
    runs = [int(match.group("tests")) for match in PYTHON_RAN.finditer(output)]

    if not runs:
        raise CheckFailed(
            "No 'Ran N tests' line found. If this says 'Start directory is not "
            "importable', the suite was run from Core/ — it must run from the "
            "repository root."
        )
    if not PYTHON_OK.search(output):
        raise CheckFailed("The Python suite did not report OK.")

    total = sum(runs)
    if total != expected_total:
        direction = "dropped" if total < expected_total else "grew"
        raise CheckFailed(
            f"Python test count {direction}: expected {expected_total}, ran {total}. "
            + (
                "Tests have gone missing."
                if total < expected_total
                else f"If that is intended, set `python.total_tests` to {total}."
            )
        )

    return f"Python: {total} tests"


def load_baseline(path: Path) -> dict:
    try:
        return json.loads(path.read_text())
    except FileNotFoundError:
        raise CheckFailed(f"No baseline at {path}.") from None


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--swift", type=Path, help="file holding `swift test` output")
    parser.add_argument("--python", type=Path, help="file holding `unittest` output")
    parser.add_argument(
        "--app", type=Path, help="file holding the app target's `xcodebuild test` output"
    )
    parser.add_argument("--baseline", type=Path, default=DEFAULT_BASELINE)
    args = parser.parse_args(argv)

    if not args.swift and not args.python and not args.app:
        parser.error("give --swift, --python, --app, or some combination")

    try:
        baseline = load_baseline(args.baseline)
        results = []
        if args.swift:
            results.append(
                check_swift(
                    args.swift.read_text(),
                    expected_total=baseline["swift"]["total_tests"],
                )
            )
        if args.python:
            results.append(
                check_python(
                    args.python.read_text(),
                    expected_total=baseline["python"]["total_tests"],
                )
            )
        if args.app:
            results.append(
                check_app(
                    args.app.read_text(),
                    expected_total=baseline["app"]["total_tests"],
                )
            )
    except CheckFailed as error:
        print(f"FAIL: {error}", file=sys.stderr)
        return 1

    for line in results:
        print(f"OK: {line}")
    return 0


if __name__ == "__main__":
    sys.exit(main())

#!/usr/bin/env python3
"""Assert the app tests do not read the simulator's real `UserDefaults`.

Run from the repo root::

    python3 tools/check_test_isolation.py
    python3 -m unittest discover -s tools -p 'test_*.py' -t .   # via its tests

## What this is for

`DashboardModel.init` defaults its three preference stores to shared singletons
backed by the standard `UserDefaults`. The test host runs under the app's bundle
identifier, so a bare `DashboardModel()` in a test inherits whatever is on the
simulator. A `connection.scaleSource` written by hand to take a screenshot once
failed two unrelated tests on the next run, and the failure mimicked the
The test de-flake work parallel-execution flake closely enough to be misfiled as one.

`App/ExactExtractTests/TestSupport.swift` fixes that with `isolatedModel()`.
This script is what stops the fix eroding: a convention nobody checks is a
convention that decays, and the next bare `DashboardModel()` would reintroduce
an invisible dependency on machine state that only shows up as an
unreproducible failure weeks later.

## On trusting this checker

⚠️ A checker that finds nothing is indistinguishable from one that examined
nothing. So it reports how many files and call sites it actually scanned, and
``--self-test`` proves it still catches the pattern it exists to catch. The
counts are asserted by ``tools/test_check_test_isolation.py`` rather than left
for a human to notice.
"""

from __future__ import annotations

import os
import re
import sys

REPO_ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
TESTS_DIR = os.path.join(REPO_ROOT, "App", "ExactExtractTests")
HELPER_FILE = "TestSupport.swift"

# ANY `DashboardModel(` in a test, not just a bare one.
#
# ⚠️ This rule started as "bare `DashboardModel()` only", on the reasoning that
# passing a store is choosing one explicitly. That was wrong, and the
# hostile-preference run proved it: `DashboardModel(scalingStore: store)`
# isolates the scaling store and silently leaves `connection: .shared`, so a
# planted `connection.machine = real` made the model build a real BLE link, no
# demo shot ran, and four TelemetryScalingTests failed on a timeout that looked
# nothing like a preferences problem.
#
# Choosing *one* store is not choosing them all, and a partially-isolated model
# is harder to spot than a bare one. So the rule is: tests construct models
# through `isolatedModel()`, which fills in whatever the caller did not name.
CONSTRUCTED_MODEL = re.compile(r"\bDashboardModel\(")

# Raw suite construction outside the helper: each of these is a place that could
# forget `removePersistentDomain`, so they are funnelled through one function.
RAW_SUITE = re.compile(r"UserDefaults\(\s*suiteName:")

# `.standard` in a test is the simulator's own domain, which is the whole bug.
STANDARD_DEFAULTS = re.compile(r"UserDefaults\.standard")


def swift_files(directory: str) -> list[str]:
    return sorted(
        os.path.join(directory, name)
        for name in os.listdir(directory)
        if name.endswith(".swift")
    )


def strip_comments(source: str) -> str:
    """Drop `//` lines and `/* */` blocks.

    Without this the helper file's own prose — which names the banned pattern in
    order to explain it — reads as a violation.
    """
    source = re.sub(r"/\*.*?\*/", "", source, flags=re.DOTALL)
    return "\n".join(
        line for line in source.splitlines() if not line.lstrip().startswith("//")
    )


def scan(directory: str = TESTS_DIR) -> dict:
    findings: list[str] = []
    scanned = 0
    call_sites = 0

    for path in swift_files(directory):
        name = os.path.basename(path)
        with open(path, "r", encoding="utf-8") as handle:
            code = strip_comments(handle.read())
        scanned += 1
        call_sites += len(re.findall(r"\bisolatedModel\(", code))

        for number, line in enumerate(code.splitlines(), start=1):
            if CONSTRUCTED_MODEL.search(line) and name != HELPER_FILE:
                findings.append(
                    "%s:%d  DashboardModel(…) — use isolatedModel() from %s. Naming "
                    "only some stores still leaves the rest reading the simulator."
                    % (name, number, HELPER_FILE)
                )
            if STANDARD_DEFAULTS.search(line):
                findings.append(
                    "%s:%d  UserDefaults.standard — that is the simulator's own "
                    "domain, which is the bug this check exists for" % (name, number)
                )
            if RAW_SUITE.search(line) and name != HELPER_FILE:
                findings.append(
                    "%s:%d  raw UserDefaults(suiteName:) — use isolatedDefaults() "
                    "from %s, which guarantees an empty domain"
                    % (name, number, HELPER_FILE)
                )

    return {"findings": findings, "files_scanned": scanned, "call_sites": call_sites}


def _self_test() -> int:
    """Prove the instrument works before believing its reading."""
    import tempfile

    with tempfile.TemporaryDirectory() as tmp:
        with open(os.path.join(tmp, "Bad.swift"), "w", encoding="utf-8") as handle:
            handle.write("let model = DashboardModel()\n")
        caught = scan(tmp)["findings"]
    if len(caught) != 1:
        print("SELF-TEST FAILED: planted violation not caught", file=sys.stderr)
        return 1
    print("self-test ok: a planted DashboardModel() is caught")
    return 0


def main(argv: list[str]) -> int:
    if "--self-test" in argv:
        return _self_test()

    result = scan()
    if result["files_scanned"] == 0:
        print("ERROR: scanned no files — is %s still the test directory?" % TESTS_DIR,
              file=sys.stderr)
        return 2

    if result["findings"]:
        print("App tests must not read the simulator's UserDefaults:\n",
              file=sys.stderr)
        for finding in result["findings"]:
            print("  " + finding, file=sys.stderr)
        return 1

    print("OK: %d app test files scanned, %d isolatedModel() call sites, "
          "no shared-state reads" % (result["files_scanned"], result["call_sites"]))
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))

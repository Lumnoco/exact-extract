#!/usr/bin/env python3
"""Stop the God object reforming.

`DashboardModel` was the largest maintainability liability in the codebase: one
type with every responsibility the Core library had carefully separated. Four
collaborators were extracted along the seams Core already exposed —
``ScaleCoordinator``, ``StopAtWeightCoordinator``, ``ShotStoreCoordinator``,
``LinkHealthMonitor`` — and three more when it reached the ceiling again
: ``ScalingEvidence``, ``FrameJournalSwitch``,
``BackgroundArchiveCover``.

    python3 tools/check_model_size.py

## ⚠️ The headline number was 41% documentation

The issue opened with "1606 LOC, ~76 stored properties". After the extractions
the file is *no shorter*, which reads like the refactor failed. It did not —
that number counted doc comments, and this codebase writes a lot of them
deliberately.

Measured by kind, the same file is ~620 lines of **code** carrying ~650 lines of
**documentation**. Counting them together is what made a 620-line view model
look like a 1600-line God object, and it is why the ceilings here are on code
and stored properties rather than on the file length.

## Why a checker rather than a review note

The same reasoning as `check_test_isolation.py`: a rule nobody can violate by
accident beats a convention that decays. Nothing stopped the next feature
putting another responsibility back into `DashboardModel`, and the extraction
would have quietly undone itself.

The ceilings are **the current measurement plus a little headroom**, not a
target. They are meant to make growth a deliberate act with a diff attached —
raise them when there is a reason, and say what it is.
"""

import argparse
import pathlib
import re
import sys

MODEL = pathlib.Path("App/ExactExtract/DashboardModel.swift")

# Set at the dashboard split's measurement (597 code lines, 50 stored properties) plus
# headroom for ordinary work, not for a new responsibility. The script prints
# the current figures; this comment only says where the ceiling came from.
MAX_CODE_LINES = 650
MAX_STORED_PROPERTIES = 56

# The seams the decomposition established. A collaborator going missing means
# its responsibility went back into the model, which the line count alone would
# not necessarily catch — the model could absorb it while some other section
# shrank.
REQUIRED_COLLABORATORS = (
    "App/ExactExtract/ScaleCoordinator.swift",
    "App/ExactExtract/StopAtWeightCoordinator.swift",
    "App/ExactExtract/ShotStoreCoordinator.swift",
    "App/ExactExtract/LinkHealthMonitor.swift",
    "App/ExactExtract/ScalingEvidence.swift",
    "App/ExactExtract/FrameJournalSwitch.swift",
    "App/ExactExtract/BackgroundArchiveCover.swift",
)

STORED_PROPERTY = re.compile(r"\s+(?:private(?:\(set\))? )?(?:var|let) \w+\s*[:=]")


def measure(path=MODEL):
    """(code lines, doc lines, comment lines, blank lines, stored properties)."""
    lines = pathlib.Path(path).read_text().splitlines()
    doc = sum(1 for line in lines if line.strip().startswith("///"))
    comment = sum(
        1 for line in lines
        if line.strip().startswith("//") and not line.strip().startswith("///"))
    blank = sum(1 for line in lines if not line.strip())
    code = len(lines) - doc - comment - blank
    # A computed property opens a brace on the same line; a stored one does not.
    stored = sum(
        1 for line in lines if STORED_PROPERTY.match(line) and "{" not in line)
    return code, doc, comment, blank, stored


def check(path=MODEL, out=sys.stdout):
    """Return a list of failures; empty means the shape is holding."""
    failures = []
    code, doc, comment, blank, stored = measure(path)
    print(f"{path}: {code} code, {doc} doc, {comment} comment, {blank} blank; "
          f"{stored} stored properties", file=out)

    if code > MAX_CODE_LINES:
        failures.append(
            f"{code} code lines exceeds the {MAX_CODE_LINES} ceiling. Extract a "
            "responsibility, or raise the ceiling in this file and say why.")
    if stored > MAX_STORED_PROPERTIES:
        failures.append(
            f"{stored} stored properties exceeds the {MAX_STORED_PROPERTIES} "
            "ceiling. A new stored property on this type is usually a "
            "responsibility that belongs on a collaborator.")
    for collaborator in REQUIRED_COLLABORATORS:
        if not pathlib.Path(collaborator).exists():
            failures.append(
                f"{collaborator} is gone — if its responsibility moved back into "
                "DashboardModel the decomposition has been undone.")
    return failures


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--path", default=MODEL)
    args = parser.parse_args()

    failures = check(pathlib.Path(args.path))
    for failure in failures:
        print(f"FAIL: {failure}", file=sys.stderr)
    if failures:
        return 1
    print("ok: the decomposition is holding")
    return 0


if __name__ == "__main__":
    sys.exit(main())

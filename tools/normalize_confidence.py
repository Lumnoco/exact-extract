#!/usr/bin/env python3
"""One-shot migration: normalise `confidence` across tests/vectors/*.json.

The field had drifted to 18 distinct values across 151 claims, several of them
prose. That is fine for a human reading one file and useless for ranking every
claim by how badly it needs testing — which is what the hardware session needs
.

Three changes, all information-preserving:

1. **`confidence` becomes a closed four-value scale**: confirmed, likely,
   possible, guess. The prose is not discarded — it moves to
   `confidence_note`, where it stays readable without being in the way of a
   sort.

2. **Compound claims keep their weakest aspect.** "confirmed (cmd) / guess
   (payload)" is really two claims, and the honest single confidence for the
   pair is the *lower* one: the command byte being certain does not make the
   payload any less of a guess, and the payload is the part a session should
   go and test. The detail survives in `confidence_note`.

3. **`confirmed-unused` is split into two fields.** It was conflating a
   confidence with a fact about the vendor app, and the telemetry-semantics work is the standing
   proof of why that is dangerous: register 1417 was `confirmed-unused`,
   which was a true statement about the app and a false one about the machine
   — the register is real, useful, and the app simply never reads it. It now
   becomes `confidence: confirmed` plus `app_reads: false`, so "the app does
   not touch this" stops masquerading as "we are unsure about this".

Idempotent: a file already carrying the closed vocabulary is left alone.

    python3 tools/normalize_confidence.py [--dry-run]
"""

import json
import pathlib
import re
import sys

DRY_RUN = "--dry-run" in sys.argv

# The closed scale, weakest last. Order matters: `weakest()` relies on it.
SCALE = ["confirmed", "likely", "possible", "guess"]

# Exact strings, lowercased and stripped, that map straight onto the scale.
#
# "high" maps to `confirmed` rather than a level of its own: every use of it in
# this corpus means "read directly out of the app's own code", which is the
# same standing as `confirmed`. Two words for one idea is how the vocabulary
# drifted in the first place.
DIRECT = {
    "confirmed": "confirmed",
    "high": "confirmed",
    "likely": "likely",
    "medium-high": "likely",
    "medium": "possible",
    "guess": "guess",
    "unresolved": "guess",
}

# Words appearing inside prose, longest first so "medium-high" wins over
# "medium".
IN_PROSE = [
    ("confirmed", "confirmed"),
    ("medium-high", "likely"),
    ("likely", "likely"),
    ("medium", "possible"),
    ("unresolved", "guess"),
    ("guess", "guess"),
    ("high", "confirmed"),
    ("low", "guess"),
]


def weakest(levels):
    """The least certain of several aspects — what the claim as a whole is worth."""
    return max(levels, key=SCALE.index)


def classify(raw):
    """(level, note) for one raw confidence string."""
    text = str(raw).strip()
    key = text.lower()

    if key in DIRECT:
        return DIRECT[key], None

    # `confirmed-unused` is handled by the caller: it is not a confidence.
    if key == "confirmed-unused":
        return "confirmed", None

    # Prose. Take every level word it mentions and keep the weakest, so a claim
    # that is certain about one half and guessing about the other sorts by the
    # half that needs testing.
    found = [level for word, level in IN_PROSE if re.search(rf"\b{word}\b", key)]
    if found:
        return weakest(found), text
    return "guess", text


def migrate(node, stats):
    if isinstance(node, dict):
        raw = node.get("confidence")
        if isinstance(raw, str):
            key = raw.strip().lower()
            already_clean = key in SCALE and "confidence_note" not in node
            if key == "confirmed-unused":
                # The split. `app_reads` is a fact about the vendor app; the
                # confidence is about the register.
                node["confidence"] = "confirmed"
                node["app_reads"] = False
                node.setdefault(
                    "confidence_note",
                    "Was `confirmed-unused`. The vendor app never reads this; that is a "
                    "fact about the app, not about the machine.")
                stats["split"] += 1
            elif not already_clean:
                level, note = classify(raw)
                node["confidence"] = level
                if note:
                    node.setdefault("confidence_note", note)
                    stats["prose"] += 1
                stats[f"-> {level}"] += 1
        for value in node.values():
            migrate(value, stats)
    elif isinstance(node, list):
        for value in node:
            migrate(value, stats)


def main():
    import collections

    total = collections.Counter()
    for path in sorted(pathlib.Path("tests/vectors").glob("*.json")):
        data = json.loads(path.read_text())
        stats = collections.Counter()
        migrate(data, stats)
        if stats and not DRY_RUN:
            path.write_text(json.dumps(data, indent=2, ensure_ascii=False) + "\n")
        if stats:
            print(f"{path.name}: {dict(stats)}")
            total.update(stats)
    print("\ntotal:", dict(total))
    if DRY_RUN:
        print("(dry run — nothing written)")


if __name__ == "__main__":
    main()

#!/usr/bin/env python3
"""Check a capture against what the protocol map predicts.

Run this **before packing up**, while the machine is still hot. The failure
mode it exists to prevent is ending a session with a lot of data and finding
out weeks later that it did not cover the open questions — at which point the
machine is somewhere else.

    python3 tools/verify_capture.py capture.pklg
    python3 tools/verify_capture.py capture.pklg --json

## What it can and cannot tell you

**It can confirm an encoding.** `commands.json` predicts an exact frame for
each command. If those bytes appear on the wire, our encoding is right — that
is a byte-for-byte match, not an inference, and it is the strongest thing a
passive capture can give you.

**It can find registers that move.** A register the vendor app never reads is
invisible to static analysis by definition (the telemetry-semantics work — register 1417 was real,
useful, and unread). A capture is the only thing that can show one changing.

**It cannot confirm a meaning.** Seeing register 6 move does not prove it is
pressure. So a moving register is reported as *observed*, never as *confirmed*,
and the verdict vocabulary keeps those apart on purpose. Watching a number
change and deciding what it means are different acts, and only the first one is
something this script did.

Verdicts:

    CONFIRMED    the exact predicted bytes were seen on the wire
    OBSERVED     something moved that our map says should; consistent, not proof
    CONTRADICTED the capture disagrees with the map — the valuable outcome
    UNSEEN       the capture says nothing either way
"""

import argparse
import collections
import json
import pathlib
import sys

sys.path.insert(0, str(pathlib.Path(__file__).resolve().parent.parent))

from tools import decode_telemetry, pklg_decode  # noqa: E402

VECTORS = pathlib.Path("tests/vectors")


def load(name):
    return json.loads((VECTORS / name).read_text())


def verify_commands(frames):
    """Did we see the exact bytes `commands.json` predicts?"""
    seen = {bytes(f.value).hex().upper() for f in frames}
    results = []
    for entry in load("commands.json"):
        predicted = str(entry.get("hex", "")).upper()
        if not predicted:
            continue
        results.append({
            "claim": entry["name"],
            "file": "commands.json",
            "verdict": "CONFIRMED" if predicted in seen else "UNSEEN",
            "detail": (
                f"predicted frame {predicted} seen on the wire"
                if predicted in seen
                else f"{predicted} never appeared"),
            "actuating": bool(entry.get("actuating")),
        })
    return results


def telemetry_registers(frames):
    """Every telemetry frame's registers, as a list of lists."""
    decode_map = decode_telemetry.load_map()
    blocks = []
    for frame in frames:
        if frame.outbound:
            continue
        try:
            blocks.append(decode_telemetry.parse_frame(bytes(frame.value), decode_map))
        except decode_telemetry.DecodeError:
            continue
    return blocks


def verify_telemetry(frames):
    blocks = telemetry_registers(frames)
    results = []
    telemetry = load("telemetry-057c.json")

    if not blocks:
        return results, 0

    width = max(len(b) for b in blocks)
    moved, span = {}, {}
    for index in range(width):
        values = [b[index] for b in blocks if index < len(b)]
        if not values:
            continue
        moved[index] = len(set(values)) > 1
        span[index] = (min(values), max(values))

    for entry in telemetry.get("registers", []):
        index = entry.get("index")
        if index is None or index not in moved:
            continue
        name = entry.get("field") or f"register {index}"
        app_reads = entry.get("app_reads")
        low, high = span[index]

        if app_reads is False and moved[index]:
            # The telemetry-semantics work case, and the single most valuable thing a passive
            # capture can turn up: a register the app never looks at, carrying
            # a live value. Static analysis could never have found this.
            verdict, detail = (
                "CONTRADICTED",
                f"marked unread by the app, but moved {low}..{high} — a live register "
                f"the app ignores (cf.  / reg 1417)")
        elif app_reads is False:
            verdict, detail = "UNSEEN", f"unread by the app and flat at {low} here"
        elif moved[index]:
            verdict, detail = "OBSERVED", f"moved {low}..{high}, consistent with a live field"
        else:
            # Not a contradiction: plenty of real fields are constant on an
            # idle machine. It is a gap in the capture, not a fault in the map.
            verdict, detail = "UNSEEN", f"flat at {low} — this capture does not exercise it"

        results.append({
            "claim": f"reg {index} ({name})",
            "file": "telemetry-057c.json",
            "verdict": verdict,
            "detail": detail,
            "actuating": False,
        })
    return results, len(blocks)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("capture", help="a PacketLogger .pklg")
    parser.add_argument("--json", action="store_true")
    args = parser.parse_args()

    data = pathlib.Path(args.capture).read_bytes()
    frames, _handles, _counts = pklg_decode.decode_capture(data)

    results = verify_commands(frames)
    telemetry, block_count = verify_telemetry(frames)
    results += telemetry

    if args.json:
        print(json.dumps(results, indent=2))
        return

    tally = collections.Counter(r["verdict"] for r in results)
    print(f"{args.capture}: {len(frames)} frames, {block_count} telemetry blocks\n")

    for verdict in ("CONTRADICTED", "CONFIRMED", "OBSERVED", "UNSEEN"):
        rows = [r for r in results if r["verdict"] == verdict]
        if not rows:
            continue
        print(f"{verdict}  ({len(rows)})")
        # Contradictions are the point of running this, so they are never
        # elided; the rest are summarised.
        shown = rows if verdict == "CONTRADICTED" else rows[:10]
        for row in shown:
            mark = "⚡" if row["actuating"] else " "
            print(f"  {mark} {row['claim']}: {row['detail']}")
        if len(rows) > len(shown):
            print(f"    … and {len(rows) - len(shown)} more")
        print()

    print("—" * 60)
    print("  ".join(f"{k} {v}" for k, v in sorted(tally.items())))
    if tally["CONTRADICTED"]:
        print("\n⚠️  The capture disagrees with the map. That is the useful outcome —")
        print("    reconcile before the machine goes away, not after.")
    if not tally["CONFIRMED"]:
        print("\n⚠️  Nothing confirmed. If the app was driving the machine during this")
        print("    capture, that is a reason to check the capture itself before trusting")
        print("    the conclusion that nothing matched.")


if __name__ == "__main__":
    main()

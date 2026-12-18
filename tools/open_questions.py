#!/usr/bin/env python3
"""What the hardware session has to answer, ranked.

Reads every claim in `tests/vectors/*.json` and reports the ones that are not
settled, worst first, each mapped to the run in a research note that is not in the public release
that would settle it.

## What "settled" means here, and why almost nothing is

A claim is settled only when it is **`confirmed` by `our-live-capture`**. Both
halves are load-bearing, and the second is the one that surprises people:

`confidence` says how sure we are of the *conclusion*. `evidence_source` says
how we *know*. A claim read straight out of the vendor app's own code is
legitimately `confirmed` — and still completely untested against the machine,
because **static analysis of a client can only tell you what the client does**.
The telemetry-semantics work is the standing proof: register 1417 was marked `confirmed-unused`,
which was a true statement about the app and a false one about the machine. The
register is real, it is useful, and the app simply never reads it. No amount of
re-reading the app would have found it.

So `confirmed` here is not a synonym for "done". It is "we are confident about
the app". The session is what turns that into confidence about the machine.

### `our-firmware-re` is a different kind of static

Added when the STM32 image started answering questions the app never could
. It is still static — the code could be a version this machine
does not run, or a path that never executes — so it is **not** `our-live-capture`
and does not settle a claim.

But the telemetry-semantics work failure mode does not apply to it. That trap was "a true
statement about the app, a false one about the machine", and reading the
*machine's own code* is not exposed to it. So this ranks above
`our-static-analysis` and below a capture, and it is worth distinguishing rather
than folding into either: a claim sourced here needs confirming, but it does not
need re-deriving.

## Ranking

`risk = uncertainty x impact`, where impact is a documented per-file weight
rather than a hand-label on 151 rows — a table you can argue with beats a
number nobody can reconstruct. Anything that actuates the machine is floored at
the top band regardless: being wrong about a coil that moves water is not the
same class of wrong as being wrong about a display field.

    python3 tools/open_questions.py                # ranked table
    python3 tools/open_questions.py --run 02       # just what a hardware capture settles
    python3 tools/open_questions.py --json         # machine-readable
    python3 tools/open_questions.py --summary      # one line, for during the session
"""

import argparse
import collections
import json
import pathlib

VECTORS = pathlib.Path("tests/vectors")

# How unsure we are. Higher is worse.
UNCERTAINTY = {"confirmed": 1, "likely": 2, "possible": 3, "guess": 4}

# How much being wrong costs, per file. Documented so it can be argued with.
IMPACT = {
    # Frames we would actually send. Wrong here moves water or heats metal.
    "commands.json": 4,
    # Every shot in the archive is decoded through this. A wrong scaling flag
    # is a clean 10x error across the whole history.
    "telemetry-057c.json": 4,
    # Upload path. The mode-2 frame investigation's short write and the zero-target header question's silent refusal both live
    # here, and both fail in ways that look like nothing happening.
    "curve-encoding.json": 3,
    # Written to the machine, but individually and reversibly.
    "settings-0183.json": 3,
    # Mostly the Milo, which is a second device we do not have yet.
    "link-registers.json": 2,
    # Observed inbound only; we never send these.
    "ff55-frames.json": 1,
}

# Which run in docs/13 puts each file's claims to the test.
RUNS = {
    "telemetry-057c.json": ("02", "idle telemetry + the flags"),
    "settings-0183.json": ("03", "settings sweep, one field at a time"),
    "commands.json": ("05", "coil sweep (and 04/08 for the actuating ones)"),
    "curve-encoding.json": ("06", "curve upload, mode 1 and mode 2"),
    "link-registers.json": ("07", "the Milo"),
    "ff55-frames.json": ("01", "cold connect"),
}


def claims():
    """Every claim in the corpus, flattened."""
    for path in sorted(VECTORS.glob("*.json")):
        data = json.loads(path.read_text())

        def walk(node, trail):
            if isinstance(node, dict):
                if "confidence" in node:
                    yield build(path.name, node, trail)
                for key, value in node.items():
                    yield from walk(value, f"{trail}/{key}")
            elif isinstance(node, list):
                for item in node:
                    yield from walk(item, trail)

        yield from walk(data, "")


def identify(node, trail):
    """A human-readable handle for one claim.

    Telemetry registers are the awkward case: an unread one has `field: null`
    by definition — that is what makes it unread — so falling through to the
    container name would print "registers" seven times and hide exactly the
    rows the telemetry-semantics work says to pay attention to. Fall back to the register index.
    """
    for key in ("name", "purpose", "field", "description"):
        value = node.get(key)
        if isinstance(value, str) and value.strip():
            return value.strip()[:52]
    if "index" in node:
        role = node.get("role")
        suffix = f" ({role})" if isinstance(role, str) and role else ""
        return f"register {node['index']}{suffix}"[:52]
    return (trail.rsplit("/", 1)[-1] or "?")[:52]


def build(filename, node, trail):
    confidence = node.get("confidence", "guess")
    source = node.get("evidence_source", "our-static-analysis")
    uncertainty = UNCERTAINTY.get(confidence, 4)
    impact = IMPACT.get(filename, 2)

    # Anything that actuates is floored at the top impact band. Being wrong
    # about a coil that starts the pump is not the same class of wrong as
    # being wrong about a field on a status screen.
    actuating = bool(node.get("actuating"))
    if actuating:
        impact = max(impact, 4)

    return {
        "file": filename,
        "name": identify(node, trail),
        "confidence": confidence,
        "evidence_source": source,
        "actuating": actuating,
        # A fact about the vendor app, not the machine — and the reason a
        # register can look uninteresting and not be.
        "app_reads": node.get("app_reads"),
        "settled": confidence == "confirmed" and source == "our-live-capture",
        "risk": uncertainty * impact,
        "run": RUNS.get(filename, ("--", "unmapped"))[0],
        "run_label": RUNS.get(filename, ("--", "unmapped"))[1],
    }


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--run", help="only claims settled by this runsheet run")
    parser.add_argument("--json", action="store_true")
    parser.add_argument("--summary", action="store_true")
    parser.add_argument("--limit", type=int, default=25)
    parser.add_argument("--all", action="store_true", help="include settled claims")
    args = parser.parse_args()

    everything = list(claims())
    open_ones = [c for c in everything if args.all or not c["settled"]]
    if args.run:
        open_ones = [c for c in open_ones if c["run"] == args.run]
    open_ones.sort(key=lambda c: (-c["risk"], c["file"], c["name"]))

    settled = sum(1 for c in everything if c["settled"])
    if args.summary:
        print(f"{settled}/{len(everything)} claims settled by our own capture; "
              f"{len(everything) - settled} open")
        return
    if args.json:
        print(json.dumps(open_ones, indent=2))
        return

    print(f"{len(everything)} claims in the protocol map. "
          f"{settled} settled by our own capture, {len(everything) - settled} open.\n")

    if settled == 0:
        print("⚠️  Nothing has been verified against our machine yet — every claim below")
        print("    rests on reading the vendor's app. `confirmed` means confident about")
        print("    the app, which  showed can be true of the app and false of the")
        print("    machine.\n")

    by_run = collections.Counter(c["run"] for c in open_ones)
    print("By run:")
    for run, count in sorted(by_run.items()):
        label = next(c["run_label"] for c in open_ones if c["run"] == run)
        print(f"  Run {run}  {count:3d}  {label}")

    print(f"\nHighest risk first (showing {min(args.limit, len(open_ones))}):\n")
    print(f"{'risk':>4}  {'run':>3}  {'confidence':<10}  {'act':<3}  {'name'}")
    print("-" * 92)
    for claim in open_ones[: args.limit]:
        act = "⚡" if claim["actuating"] else ""
        print(f"{claim['risk']:>4}  {claim['run']:>3}  {claim['confidence']:<10}  "
              f"{act:<3}  {claim['name']}  ({claim['file'].replace('.json', '')})")

    unread = [c for c in open_ones if c["app_reads"] is False]
    if unread:
        print(f"\n⚠️  {len(unread)} claim(s) the vendor app never reads. Static analysis")
        print("    cannot say anything about these at all — only the machine can:")
        for claim in unread[:8]:
            print(f"      {claim['name']}  ({claim['file'].replace('.json', '')})")


if __name__ == "__main__":
    main()

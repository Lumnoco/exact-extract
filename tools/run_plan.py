#!/usr/bin/env python3
"""The exact bytes for every planned write, worked out at a desk.

Prints, per runsheet run, the request frame we intend to send and the response
we expect back — so on the day the job is *compare*, not *derive*. Deriving a
Modbus frame next to a hot machine with a portafilter out is how the wrong
register gets written.

    python3 tools/run_plan.py --run 05
    python3 tools/run_plan.py --all
    python3 tools/run_plan.py --json

## Why the expected response is worth precomputing

Modbus makes three of our five function codes fully predictable:

* **FC05** (write coil) and **FC06** (write register) echo the request **byte
  for byte**. So we know the whole response in advance, and a mismatch is
  immediately interesting.
* **FC10** (write multiple) answers with address and quantity only — eight
  bytes we can write down now.
* **FC01/FC03** (reads) have a predictable *length* and unknowable data.

That means for every write in the plan there is an exact string to compare
against, and `tools/verify_capture.py` can check both directions of the
exchange rather than just what we sent.

## ⚠️ Silence is not success

The failure that matters here is not an exception response. The zero-target header question: a curve
header with a zero target is **accepted** — every register write echoes
normally — and then coil 150 does nothing. No error, no exception, nothing on
the wire to say why. Indistinguishable from a client that never sent the start
command.

So "the response matched" means the frame was well-formed and accepted. It does
not mean the machine did the thing. Only telemetry, or the machine's own
behaviour, can tell you that — which is why each entry carries a `then_watch`.
"""

import argparse
import json
import pathlib
import sys

sys.path.insert(0, str(pathlib.Path(__file__).resolve().parent.parent))

from tools.decode_settings import crc16_modbus  # noqa: E402

COMMANDS = pathlib.Path("tests/vectors/commands.json")


def with_crc(body):
    """Append the Modbus CRC, **little-endian**, and return uppercase hex.

    The endianness is the easy thing to get backwards and the hard thing to
    notice: a reversed CRC produces a frame the machine silently ignores rather
    than one it rejects. `test_run_plan.py` rebuilds every frame in
    `commands.json` from its own fields and checks the result matches the
    stored hex, which is what keeps this honest.
    """
    crc = crc16_modbus(bytes(body))
    return (bytes(body) + crc.to_bytes(2, "little")).hex().upper()

# Permanently blocked. `docs/13` §Phase 2 puts it plainly: these are blocked
# with no override. They are listed here so the plan can *name* them as
# excluded rather than silently omitting them — a sweep that quietly skips
# three addresses looks identical to one that forgot they exist.
BLOCKED = {
    0xFF00: "OTA entry — REBOOTS the machine into its bootloader. "
            "The write echoes like any other FC06 first, so nothing on the wire "
            "distinguishes it until the machine goes away",
    0x05A3: "factory recovery — wipes user settings",
    0x065C: "save factory settings — service operation",
    0x065D: "erase factory settings — destructive service operation",
}

# Calibration writes are not in BLOCKED because they are recoverable, but they
# reconfigure the machine's scale and have no place in a sweep.
HANDS_OFF = {
    0x05A5: "submits a scale calibration",
    0x05A6: "arms scale calibration",
}

RUN_FOR_FC = {
    "05": ("05", "coil sweep"),
    "06": ("03", "settings sweep, one field at a time"),
    "10": ("06", "curve upload"),
    "03": ("02", "reads — safe, do these first"),
    "01": ("02", "reads — safe, do these first"),
    "ff55": ("01", "cold connect (non-Modbus family)"),
}


def expected_response(entry):
    """(hex_or_None, explanation) for one command's response."""
    fc = str(entry.get("fc", "")).lower()
    request = str(entry.get("hex", "")).upper()
    address = entry.get("address")
    quantity = entry.get("quantity")

    if fc in ("05", "06"):
        # The slave echoes the request unchanged. The whole frame is known.
        return request, "exact echo of the request"

    if fc == "10":
        # slave, fc, address(2), quantity(2), CRC — nothing else.
        if address is None or quantity is None:
            return None, "FC10, but the map has no address/quantity to build from"
        body = bytes([0x01, 0x10]) + int(address).to_bytes(2, "big") \
            + int(quantity).to_bytes(2, "big")
        return with_crc(body), "address + quantity echoed"

    if fc == "03":
        if quantity is None:
            return None, "FC03 read; length depends on quantity, which the map omits"
        total = 3 + 2 * int(quantity) + 2
        return None, f"FC03 read: {total} bytes — 01 03 {2 * int(quantity):02X} <data> CRC"

    if fc == "01":
        if quantity is None:
            return None, "FC01 read; length depends on quantity, which the map omits"
        data_bytes = (int(quantity) + 7) // 8
        total = 3 + data_bytes + 2
        return None, f"FC01 read: {total} bytes — 01 01 {data_bytes:02X} <bits> CRC"

    return None, "non-Modbus (FF55 family) — see tests/vectors/ff55-frames.json"


def exception_frame(entry):
    """What a *refused* write looks like, so it is recognisable on sight."""
    fc = str(entry.get("fc", "")).lower()
    if fc not in ("01", "03", "05", "06", "10"):
        return None
    code = int(fc, 16) | 0x80
    # Exception code 02 (illegal data address) is the one a wrong register
    # produces; the shape is what matters, not the specific code.
    return with_crc([0x01, code, 0x02])


def safety(entry):
    address = entry.get("address")
    if address in BLOCKED:
        return "BLOCKED", BLOCKED[address]
    if address in HANDS_OFF:
        return "HANDS-OFF", HANDS_OFF[address]
    if entry.get("actuating"):
        return "ACTUATES", "moves water, heat or a motor — machine must be ready"
    return "READ", "read-only"


def then_watch(entry):
    """What tells you it actually worked, given the response cannot."""
    band, _ = safety(entry)
    if band == "READ":
        return "the decoded values themselves"
    fc = str(entry.get("fc", "")).lower()
    if fc == "10":
        return ("telemetry, and then whether the machine BREWS — the zero-target header question: a bad "
                "header is accepted and simply never starts the pump")
    if fc == "05":
        return "the machine's own behaviour; a coil echo proves receipt, not action"
    return "the next telemetry block, and the machine's display"


def build():
    entries = json.loads(COMMANDS.read_text())
    plan = []
    for entry in entries:
        band, why = safety(entry)
        response, note = expected_response(entry)
        run, label = RUN_FOR_FC.get(str(entry.get("fc", "")).lower(), ("--", "unmapped"))
        plan.append({
            "name": entry["name"],
            "run": run,
            "run_label": label,
            "fc": entry.get("fc"),
            "address": entry.get("address"),
            "safety": band,
            "safety_note": why,
            "request": str(entry.get("hex", "")).upper(),
            "expected_response": response,
            "response_note": note,
            "exception_looks_like": exception_frame(entry),
            "then_watch": then_watch(entry),
            "description": entry.get("description", ""),
        })
    return plan


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--run", help="only this runsheet run")
    parser.add_argument("--all", action="store_true", help="every run")
    parser.add_argument("--json", action="store_true")
    parser.add_argument(
        "--include-blocked", action="store_true",
        help="print the permanently-blocked frames too. They are never to be sent; "
             "this exists so they can be recognised if something else sends them.")
    args = parser.parse_args()

    plan = build()
    blocked = [p for p in plan if p["safety"] == "BLOCKED"]
    if not args.include_blocked:
        plan = [p for p in plan if p["safety"] != "BLOCKED"]
    if args.run:
        plan = [p for p in plan if p["run"] == args.run]

    if args.json:
        print(json.dumps(plan, indent=2))
        return

    if not args.run and not args.all:
        print("Pick a run with --run NN, or --all. Runs present:\n")
        for run in sorted({p["run"] for p in plan}):
            label = next(p["run_label"] for p in plan if p["run"] == run)
            count = sum(1 for p in plan if p["run"] == run)
            print(f"  --run {run}   {count:2d} frames   {label}")
        print(f"\n{len(blocked)} frame(s) permanently blocked and excluded. "
              f"See --include-blocked.")
        return

    order = {"READ": 0, "ACTUATES": 1, "HANDS-OFF": 2, "BLOCKED": 3}
    plan.sort(key=lambda p: (order.get(p["safety"], 9), p["name"]))

    for item in plan:
        mark = {"READ": "  ", "ACTUATES": "⚡", "HANDS-OFF": "✋", "BLOCKED": "⛔"}[item["safety"]]
        print(f"{mark} {item['name']}  (run {item['run']}, FC{item['fc']})")
        if item["safety"] != "READ":
            print(f"     {item['safety']}: {item['safety_note']}")
        print(f"     send      {item['request']}")
        if item["expected_response"]:
            print(f"     expect    {item['expected_response']}   ({item['response_note']})")
        else:
            print(f"     expect    {item['response_note']}")
        if item["exception_looks_like"]:
            print(f"     refused   {item['exception_looks_like']}  (illegal data address)")
        print(f"     then      {item['then_watch']}")
        print()

    print("—" * 68)
    print("⚠️  A matching response means the frame was accepted, not that the machine")
    print("    did anything. : a zero-target curve header echoes normally and")
    print("    then never starts the pump. Watch the machine, not just the wire.")
    if blocked and not args.include_blocked:
        print(f"\n⛔ {len(blocked)} destructive frame(s) excluded: "
              + ", ".join(b["name"] for b in blocked))


if __name__ == "__main__":
    main()

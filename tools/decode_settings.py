#!/usr/bin/env python3
"""Reference decoder for the Wendougee Lita LA ``0x0183`` settings block.

Standard library only. The decode rules are *data*, driven by
``tests/vectors/settings-0183.json``. See
``a research note that is not in the public release`` for the investigation.

**Read this first.** The ``0x0183`` address is confirmed (CRC-valid FC03 request
frames plus an ``FC10`` block write at register 387), but the per-field offset
map is *not*. The app keeps two overlapping holding-register blocks:

* ``getDeviceSetting``  -> FC03 ``0x0000`` qty 37  (where most named params live)
* ``getDeviceSetting2`` -> FC03 ``0x0183`` qty 16 / 64

Only two offsets inside ``0x0183`` could be placed statically
(``+9 setWaterBoxAlert``, ``+14 hotWaterMl``). Everything this module reports is
labelled with a confidence and is **not safe to write from** — the scaling and
boolean polarity need a capture.

Library use::

    from decode_settings import decode_frame, build_read_request, DecodeError
    regs = parse_frame("010320...")
    fields = decode_frame("010320...", block="0x0183")
    frame = build_read_request(387, 16)   # -> "010301830010B412"

Shell use::

    python3 tools/decode_settings.py 010320....
    python3 tools/decode_settings.py --request 387 16
    python3 tools/decode_settings.py --vectors
    python3 tools/decode_settings.py --baseline
    python3 tools/decode_settings.py --diff baseline 010380....

**Mapping the block is a diffing job, and ``--diff`` is how it is done.**
Change exactly one field in the vendor app, re-read ``0x0183``, and diff the two
reads: the offsets that moved are the answer. ``baseline`` as either argument
means the as-found read taken off the owner's machine in Run 09, so a session
needs only one new capture per field rather than two.

The failure this avoids is worth stating: without a diff, reading a change out
of 64 mostly-zero registers by eye — next to a hot machine, with the vendor app
open — is exactly the kind of task that produces a confident wrong answer.

CRC-16/MODBUS is computed for ``build_read_request`` but is **not** verified when
parsing a response frame (same policy as ``tools/decode_telemetry.py``).
"""

from __future__ import annotations

import json
import math
import os
import sys

__all__ = [
    "DecodeError",
    "load_map",
    "crc16_modbus",
    "build_read_request",
    "parse_frame",
    "decode_registers",
    "decode_frame",
    "baseline_registers",
    "diff_registers",
]

_HERE = os.path.dirname(os.path.abspath(__file__))
_MAP_PATH = os.path.join(_HERE, os.pardir, "tests", "vectors", "settings-0183.json")

_HEADER_LEN = 3
_CRC_LEN = 2
_EXPECTED_SLAVE = 0x01
_EXPECTED_FUNCTION = 0x03

_MAP_CACHE = {}


class DecodeError(ValueError):
    """Raised when a frame is not a well-formed FC03 settings response."""


def load_map(path=None):
    """Load and cache the JSON decode map."""
    path = os.path.abspath(path or _MAP_PATH)
    if path not in _MAP_CACHE:
        with open(path, "r", encoding="utf-8") as handle:
            _MAP_CACHE[path] = json.load(handle)
    return _MAP_CACHE[path]


def crc16_modbus(data):
    """CRC-16/MODBUS over ``data`` (bytes). Returned as an int (0..0xFFFF)."""
    crc = 0xFFFF
    for byte in data:
        crc ^= byte
        for _ in range(8):
            if crc & 1:
                crc = (crc >> 1) ^ 0xA001
            else:
                crc >>= 1
    return crc


def _as_bytes(frame):
    if isinstance(frame, (bytes, bytearray)):
        return bytes(frame)
    if isinstance(frame, str):
        text = "".join(frame.split())
        if len(text) % 2:
            raise DecodeError("hex string has an odd number of characters")
        try:
            return bytes.fromhex(text)
        except ValueError as exc:
            raise DecodeError("frame is not valid hex: %s" % exc) from exc
    raise DecodeError("frame must be hex str or bytes, got %s" % type(frame).__name__)


def build_read_request(register, quantity):
    """Build an FC03 read-request frame (uppercase hex, CRC appended LE)."""
    if not (0 <= register <= 0xFFFF):
        raise DecodeError("register out of range: %r" % (register,))
    if not (1 <= quantity <= 0x7D):
        raise DecodeError("quantity out of range: %r" % (quantity,))
    body = bytes(
        [
            _EXPECTED_SLAVE,
            _EXPECTED_FUNCTION,
            (register >> 8) & 0xFF,
            register & 0xFF,
            (quantity >> 8) & 0xFF,
            quantity & 0xFF,
        ]
    )
    crc = crc16_modbus(body)
    return (body + bytes([crc & 0xFF, (crc >> 8) & 0xFF])).hex().upper()


def parse_frame(frame, decode_map=None, verify_crc=None):
    """Validate FC03 framing and return the list of unsigned 16-bit registers.

    Register ``i`` occupies frame bytes ``3 + 2*i`` / ``4 + 2*i``, big-endian.
    CRC is not checked unless ``verify_crc`` (a ``bytes -> bool`` callable) is
    given.
    """
    decode_map = decode_map or load_map()
    raw = _as_bytes(frame)

    if len(raw) < _HEADER_LEN + _CRC_LEN:
        raise DecodeError("frame too short: %d bytes" % len(raw))
    if raw[0] != _EXPECTED_SLAVE:
        raise DecodeError("unexpected slave address 0x%02X" % raw[0])
    if raw[1] != _EXPECTED_FUNCTION:
        raise DecodeError("unexpected function code 0x%02X (want 0x03)" % raw[1])

    byte_count = raw[2]
    if byte_count % 2:
        raise DecodeError("byte count %d is not a whole number of registers" % byte_count)

    expected_len = _HEADER_LEN + byte_count + _CRC_LEN
    if len(raw) != expected_len:
        raise DecodeError(
            "frame length %d does not match byte count %d (expected %d)"
            % (len(raw), byte_count, expected_len)
        )

    if verify_crc is not None and not verify_crc(raw):
        raise DecodeError("CRC check failed")

    quantity = byte_count // 2
    allowed = decode_map["block"]["quantities"]
    if quantity not in allowed:
        raise DecodeError(
            "register quantity %d is not a 0x0183 settings block (want one of %s)"
            % (quantity, allowed)
        )

    data = raw[_HEADER_LEN : _HEADER_LEN + byte_count]
    return [int.from_bytes(data[i : i + 2], "big") for i in range(0, byte_count, 2)]


_CONFIDENCE_ORDER = {"confirmed": 3, "likely": 2, "guess": 1}


def _apply_transform(transform, value):
    if transform == "raw":
        return int(value)
    if transform.startswith("eq:"):
        return int(value) == int(transform[3:])
    if transform.startswith("ne:"):
        # zero-is-off / anything-else-is-on. The firmware's own idiom for a
        # boolean setting — see offset 9, where `eq:2` reported a machine
        # holding 1 as disabled.
        return int(value) != int(transform[3:])
    if transform.startswith("div_floor:"):
        return int(math.floor(int(value) / int(transform[len("div_floor:") :])))
    if transform.startswith("div:"):
        return float(value) / float(transform[4:])
    raise DecodeError("unknown transform %r" % transform)


def _entries_for(decode_map, block):
    if block in ("0x0183", "0183", 387):
        return decode_map["offsets_0x0183"], "offset"
    if block in ("0x0000", "0000", 0):
        return decode_map["sibling_offsets_0x0000"], "register"
    raise DecodeError("unknown block %r (want '0x0183' or '0x0000')" % (block,))


def decode_registers(registers, block="0x0183", decode_map=None, min_confidence="guess",
                     include_unnamed=False):
    """Decode an already-extracted register list into named settings fields.

    Only entries at or above ``min_confidence`` and with a non-null ``field`` are
    emitted (pass ``include_unnamed=True`` to also emit ``offset_<n>`` keys for
    the placed-but-unnamed slots). Out-of-range indices are skipped (the app
    falls back to its local cache in that case).
    """
    decode_map = decode_map or load_map()
    entries, key = _entries_for(decode_map, block)
    floor_rank = _CONFIDENCE_ORDER[min_confidence]

    out = {}
    for entry in entries:
        if _CONFIDENCE_ORDER[entry["confidence"]] < floor_rank:
            continue
        index = entry[key]
        if index >= len(registers):
            continue
        name = entry.get("field")
        if name is None:
            if not include_unnamed:
                continue
            name = "offset_%d" % index
        out[name] = _apply_transform(entry.get("transform", "raw"), registers[index])
    return out


def decode_frame(frame, block="0x0183", decode_map=None, min_confidence="guess",
                 include_unnamed=False, verify_crc=None):
    """Parse an FC03 response frame and decode it against ``block``."""
    decode_map = decode_map or load_map()
    registers = parse_frame(frame, decode_map=decode_map, verify_crc=verify_crc)
    return decode_registers(
        registers,
        block=block,
        decode_map=decode_map,
        min_confidence=min_confidence,
        include_unnamed=include_unnamed,
    )


def _run_vectors(decode_map):
    failures = 0
    for vector in decode_map["vectors"]:
        kind = vector["kind"]
        name = vector["name"]
        if kind == "request_frame":
            got = build_read_request(vector["input"]["register"], vector["input"]["quantity"])
            ok = got == vector["expected"]
            failures += not ok
            print("%-32s %s  %s" % (name, "ok " if ok else "FAIL", got))
        elif kind == "response":
            regs = parse_frame(vector["frame"], decode_map=decode_map)
            bad = "expected_registers" in vector and regs != vector["expected_registers"]
            for block_key in ("0x0183", "0x0000"):
                expected = vector.get("expected_fields_%s" % block_key)
                if not expected:
                    continue
                fields = decode_registers(regs, block=block_key, decode_map=decode_map,
                                          include_unnamed=True)
                for fname, fval in expected.items():
                    if fields.get(fname) != fval:
                        bad = True
            failures += bad
            print("%-32s %s" % (name, "FAIL" if bad else "ok"))
        elif kind == "response_registers":
            regs = [0] * vector["quantity"]
            for idx, val in vector.get("registers_nonzero", {}).items():
                regs[int(idx)] = val
            fields = decode_registers(regs, block="0x0183", decode_map=decode_map,
                                      include_unnamed=True)
            bad = False
            for fname, fval in vector.get("expected_fields_0x0183", {}).items():
                if fields.get(fname) != fval:
                    bad = True
            failures += bad
            print("%-32s %s   %s" % (name, "FAIL" if bad else "ok", fields))
        elif kind == "reject":
            try:
                parse_frame(vector["frame"], decode_map=decode_map)
            except DecodeError:
                print("%-32s ok   (rejected as expected)" % name)
            else:
                failures += 1
                print("%-32s FAIL  should have been rejected" % name)
        else:  # pragma: no cover
            failures += 1
            print("%-32s FAIL  unknown vector kind %r" % (name, kind))
    return 1 if failures else 0


def baseline_registers(decode_map=None):
    """The as-found `0x0183` block, read off the owner's machine in Run 09.

    The reference every one-field-at-a-time diff is taken against. Returns a
    64-entry list; see the ``as_found_baseline_run09`` vector for provenance.
    """
    decode_map = decode_map or load_map()
    for vector in decode_map.get("vectors", []):
        if vector.get("name") == "as_found_baseline_run09":
            registers = [0] * vector["quantity"]
            for offset, value in vector["registers_nonzero"].items():
                registers[int(offset)] = value
            return registers
    raise DecodeError("the as-found baseline vector is missing from the decode map")


def diff_registers(before, after, decode_map=None, block="0x0183"):
    """Which offsets moved between two reads of the same block.

    This is the whole method for mapping `0x0183`: change exactly one
    field in the vendor app, re-read the block, and see what moved. The offsets
    are the answer; everything else here is presentation.

    Returns a list of ``{offset, abs_register, before, after, delta, field,
    confidence}``, ordered by offset. ``field`` is whatever the decode map
    already claims for that offset, or ``None`` — a diff that lands on an
    unplaced offset is the *interesting* case, so an unnamed hit is reported
    just as loudly as a named one.
    """
    decode_map = decode_map or load_map()
    # The sibling 0x0000 block keys its entries by absolute `register`, not by
    # `offset` — the same number either way, since that block starts at 0.
    entries, key = _entries_for(decode_map, block)
    known = {entry[key]: entry for entry in entries}
    base = (
        int(decode_map["block"]["start_register"])
        if block in ("0x0183", "0183", 387)
        else 0)

    changes = []
    for offset in range(max(len(before), len(after))):
        was = before[offset] if offset < len(before) else None
        now = after[offset] if offset < len(after) else None
        if was == now:
            continue
        entry = known.get(offset, {})
        changes.append({
            "offset": offset,
            "abs_register": base + offset,
            "before": was,
            "after": now,
            "delta": (now - was) if isinstance(was, int) and isinstance(now, int) else None,
            "field": entry.get("field"),
            "confidence": entry.get("confidence"),
        })
    return changes


def _format_diff(changes):
    if not changes:
        return ["no registers moved — the vendor app wrote nothing to this block,\n"
                "or the change landed in 0x0000 instead (try --block 0x0000)"]
    lines = ["%-7s %-9s %-8s %-8s %-8s %s" % (
        "offset", "register", "before", "after", "delta", "candidate")]
    for change in changes:
        if change["field"]:
            candidate = "%s (%s)" % (change["field"], change["confidence"] or "?")
        elif change["confidence"]:
            candidate = "<unnamed, %s>" % change["confidence"]
        else:
            candidate = "UNPLACED — new ground"
        lines.append("%-7d %-9d %-8s %-8s %-8s %s" % (
            change["offset"], change["abs_register"],
            change["before"], change["after"],
            "" if change["delta"] is None else "%+d" % change["delta"],
            candidate))
    return lines


def _parse_registers_argument(text, decode_map):
    """Accept a frame, a comma/space-separated register list, or `baseline`."""
    if text.strip().lower() == "baseline":
        return baseline_registers(decode_map)
    cleaned = text.strip()
    if "," in cleaned or " " in cleaned:
        return [int(part, 0) for part in cleaned.replace(",", " ").split()]
    return parse_frame(cleaned, decode_map=decode_map)


def _main(argv):
    decode_map = load_map()
    if not argv or argv[0] in ("-h", "--help"):
        print(__doc__)
        return 0
    if argv[0] == "--vectors":
        return _run_vectors(decode_map)
    if argv[0] == "--baseline":
        registers = baseline_registers(decode_map)
        print(" ".join("%d:%d" % (i, v) for i, v in enumerate(registers) if v))
        return 0
    if argv[0] == "--diff":
        if len(argv) != 3:
            print(
                "usage: decode_settings.py --diff <before> <after>\n"
                "  each argument is an FC03 response frame, a register list, or "
                "the word `baseline`",
                file=sys.stderr)
            return 2
        try:
            before = _parse_registers_argument(argv[1], decode_map)
            after = _parse_registers_argument(argv[2], decode_map)
        except (DecodeError, ValueError) as exc:
            print("error: %s" % exc, file=sys.stderr)
            return 1
        for line in _format_diff(diff_registers(before, after, decode_map)):
            print(line)
        return 0
    if argv[0] == "--request":
        if len(argv) != 3:
            print("usage: decode_settings.py --request <register> <quantity>", file=sys.stderr)
            return 2
        print(build_read_request(int(argv[1], 0), int(argv[2], 0)))
        return 0
    block = "0x0183"
    if len(argv) >= 2:
        block = argv[1]
    try:
        decoded = decode_frame(argv[0], block=block, decode_map=decode_map, include_unnamed=True)
    except DecodeError as exc:
        print("error: %s" % exc, file=sys.stderr)
        return 1
    for key in sorted(decoded):
        print("%-28s %s" % (key, decoded[key]))
    return 0


if __name__ == "__main__":
    sys.exit(_main(sys.argv[1:]))

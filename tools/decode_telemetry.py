#!/usr/bin/env python3
"""Reference decoder for the Wendougee Lita LA 0x057C live-telemetry block.

Standard library only. The decode rules are *data*, not code: everything is
driven by ``tests/vectors/telemetry-057c.json``, which is also the fixture a
Swift decoder should be tested against. See
``a research note that is not in the public release`` for how the map was derived.

Usage as a library::

    from decode_telemetry import decode_frame, DecodeError
    values = decode_frame("01032C0000...")

Usage from the shell::

    python3 tools/decode_telemetry.py 01032C0000...
    python3 tools/decode_telemetry.py --vectors      # decode the bundled vectors

CRC is deliberately NOT verified here: CRC-16/MODBUS lives in ``tools/crc16.py``
(owned separately). Pass ``verify_crc=`` a callable ``(frame_bytes) -> bool`` if
you want the check wired in.
"""

from __future__ import annotations

import json
import math
import os
import sys

__all__ = [
    "DecodeError",
    "load_map",
    "decode_frame",
    "decode_registers",
    "parse_frame",
    "DEFAULT_FLAGS",
]

_HERE = os.path.dirname(os.path.abspath(__file__))
_MAP_PATH = os.path.join(_HERE, os.pardir, "tests", "vectors", "telemetry-057c.json")

#: Flag defaults matching a current-firmware Lita LA with a scale attached.
#: These are *not* telemetry registers -- see the "flags" section of the map.
DEFAULT_FLAGS = {
    "is_fast_time": True,
    # A hardware capture, 2026-09-04: measured CLEAR on our Lita LA. A 5.1 s shot
    # pumped 43 mL (avg ~8.4 mL/s) while register 18 peaked at 9 — raw that is
    # consistent, divided by ten it is a peak below its own average. See the
    # `contested` note on flags.is_fast_speed in tests/vectors/telemetry-057c.json.
    "is_fast_speed": False,
    "has_scale": True,
    "is_clean": False,
}

# Header is `01 03 <byteCount>`; trailer is a 2-byte CRC.
_HEADER_LEN = 3
_CRC_LEN = 2
_EXPECTED_SLAVE = 0x01
_EXPECTED_FUNCTION = 0x03


class DecodeError(ValueError):
    """Raised when a frame is not a well-formed 0x057C telemetry response."""


_MAP_CACHE = {}


def load_map(path=None):
    """Load and cache the JSON decode map."""
    path = os.path.abspath(path or _MAP_PATH)
    if path not in _MAP_CACHE:
        with open(path, "r", encoding="utf-8") as handle:
            _MAP_CACHE[path] = json.load(handle)
    return _MAP_CACHE[path]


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


def parse_frame(frame, decode_map=None, verify_crc=None):
    """Validate framing and return the list of unsigned 16-bit registers.

    Offsets follow the map's convention: register ``i`` occupies frame bytes
    ``3 + 2*i`` and ``4 + 2*i``, big-endian.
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
            "register quantity %d is not a 0x057C telemetry block (want one of %s)"
            % (quantity, allowed)
        )

    data = raw[_HEADER_LEN : _HEADER_LEN + byte_count]
    return [int.from_bytes(data[i : i + 2], "big") for i in range(0, byte_count, 2)]


def _apply(pipeline, value, flags):
    """Run one field's op pipeline. Returns the value, or None to omit the field."""
    for step in pipeline:
        op = step["op"]
        if op == "to_int":
            value = int(value)
        elif op == "to_double":
            value = float(value)
        elif op == "div":
            value = float(value) / step["by"]
        elif op == "div_if_flag":
            if flags.get(step["flag"], False):
                value = float(value) / step["by"]
            else:
                value = float(value)
        elif op == "clamp_max":
            value = min(float(value), float(step["value"]))
        elif op == "floor":
            value = int(math.floor(value))
        elif op == "zero_unless_flag":
            if not flags.get(step["flag"], False):
                value = 0.0
        elif op == "skip_if_flag":
            if flags.get(step["flag"], False):
                return None
        elif op == "skip_if_not_positive":
            if not value > 0:
                return None
        else:  # pragma: no cover - guards against a malformed map
            raise DecodeError("unknown pipeline op %r" % op)
    return value


def decode_registers(registers, flags=None, decode_map=None):
    """Decode an already-extracted register list into app-level fields.

    Registers beyond the end of the list read as 0, exactly as the app's
    ``_elementAtOrNull`` does (it returns null and every call site substitutes 0).
    """
    decode_map = decode_map or load_map()
    merged = dict(DEFAULT_FLAGS)
    merged.update(flags or {})

    out = {}
    for field in decode_map["fields"]:
        index = field["source_register"]
        raw = registers[index] if index < len(registers) else 0
        value = _apply(field["pipeline"], raw, merged)
        if value is not None:
            out[field["name"]] = value
    return out


def decode_frame(frame, flags=None, decode_map=None, verify_crc=None):
    """Decode a full FC03 response frame into a dict of app-level fields."""
    decode_map = decode_map or load_map()
    registers = parse_frame(frame, decode_map=decode_map, verify_crc=verify_crc)
    return decode_registers(registers, flags=flags, decode_map=decode_map)


def _main(argv):
    decode_map = load_map()
    if not argv or argv[0] in ("-h", "--help"):
        print(__doc__)
        return 0
    if argv[0] == "--vectors":
        for vector in decode_map["vectors"]:
            print("%s (qty %d)" % (vector["name"], vector["quantity"]))
            decoded = decode_frame(vector["frame"], flags=vector["flags"], decode_map=decode_map)
            for key in sorted(decoded):
                print("    %-18s %s" % (key, decoded[key]))
        return 0
    try:
        decoded = decode_frame(argv[0], decode_map=decode_map)
    except DecodeError as exc:
        print("error: %s" % exc, file=sys.stderr)
        return 1
    for key in sorted(decoded):
        print("%-18s %s" % (key, decoded[key]))
    return 0


if __name__ == "__main__":
    sys.exit(_main(sys.argv[1:]))

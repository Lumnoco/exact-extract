#!/usr/bin/env python3
"""Decode an Apple PacketLogger ``.pklg`` capture into annotated Lita frames.

Standard library only. Turns Friday's binary traces into something readable
: container -> HCI ACL -> L2CAP -> ATT -> Modbus/FF55 -> app fields.

The ATT-and-above layer -- L2CAP reassembly, ATT parsing, Modbus/FF55/Bookoo
classification, and the CLI report -- lives in ``tools/decode_att.py``
, so that a second capture container (Android's ``btsnoop_hci.log``,
``tools/btsnoop_decode.py``) can be a second **front end** onto the same
annotator rather than a second decoder. This module now only knows the
``.pklg`` container's own shape; everything below is imported.

Usage::

    python3 tools/pklg_decode.py research/captures/02-idle.pklg
    python3 tools/pklg_decode.py capture.pklg --flags none      # the 10x check
    python3 tools/pklg_decode.py capture.pklg --raw             # every record
    python3 tools/pklg_decode.py --self-test                    # no file needed

The container layout is **verified** against a real trace (2026-09-01, macOS
27.0 / BCM_4387, 7 records, whole file consumed). The byte-swapped length word
that PacketLogger actually writes is exercised by ``RealCaptureTests`` in
``tools/test_pklg_decode.py``, using bytes Apple's tool produced rather than
this module's writer.

Still unproven: an **iOS** trace (``File > New iOS Trace``). PacketLogger writes
the container, so it should be identical, but it has not been seen.

Container format (``packetlogger.c``)::

    u32 len      big-endian, unless byte-swapped (see _detect_endianness)
    u32 ts_secs
    u32 ts_usecs
    u8  type     one of PKT_*
    u8  payload[len - 9]

``len`` counts the two timestamp words plus the type byte plus the payload, so
a record occupies ``len + 4`` bytes on disk.
"""

from __future__ import annotations

import os
import struct
import sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))

import decode_att  # noqa: E402
# Not called directly in this file any more (the --flags parsing that used it
# moved into decode_att.cli_main) -- kept as a module-level name because
# tools/test_pklg_decode.py reaches it as `pklg_decode.decode_telemetry` to
# build a legacy-flags dict, and that is worth keeping importable from either
# module rather than making the test reach into decode_att instead.
import decode_telemetry  # noqa: E402,F401
from decode_att import (  # noqa: E402
    PKT_HCI_COMMAND,
    PKT_HCI_EVENT,
    PKT_SENT_ACL_DATA,
    PKT_RECV_ACL_DATA,
    PKT_SENT_SCO_DATA,
    PKT_RECV_SCO_DATA,
    PKT_LMP_SEND,
    PKT_LMP_RECV,
    PKT_SYSLOG,
    PKT_KERNEL,
    PKT_KERNEL_DEBUG,
    PKT_ERROR,
    PKT_POWER,
    PKT_NOTE,
    PKT_CONFIG,
    PKT_NEW_CONTROLLER,
    AttEvent,
    iter_att_events,
    build_handle_map,
    classify,
    DecodedFrame,
    LITA_SERVICE,
    LITA_MODBUS_CHAR,
    LITA_FF55_CHAR,
    BOOKOO_NOTIFY_CHAR,
    BOOKOO_WRITE_CHAR,
)
# Private names re-exported for tools/test_pklg_decode.py, and because this
# module's own CLI (_main, _self_test_capture) uses them.
from decode_att import report as _report  # noqa: E402
from decode_att import record_summary as _record_summary  # noqa: E402
from decode_att import describe_flags as _describe_flags  # noqa: E402

__all__ = [
    "PklgError",
    "iter_records",
    "encode_pklg",
    "AttEvent",
    "iter_att_events",
    "classify",
    "decode_capture",
]


class PklgError(ValueError):
    """Raised for a container that cannot be parsed at all."""


# MARK: - Container

#: A record header is 12 bytes; ``len`` covers everything after its own 4.
_HEADER_LEN = 12
_LEN_OVERHEAD = 8


def _detect_endianness(data: bytes) -> str:
    """Return the struct prefix for the file's length words.

    ``packetlogger.c``'s heuristic, verbatim: a plausible record length has its
    upper 16 bits clear. If instead the *lower* 16 are clear and the upper are
    not, the file was written byte-swapped.
    """
    if len(data) < 4:
        raise PklgError("file is shorter than one record header")
    (big,) = struct.unpack_from(">I", data, 0)
    if big >> 16 and not (big & 0xFFFF):
        return "<"
    return ">"


def iter_records(data: bytes):
    """Yield ``(timestamp_seconds, type_byte, payload_bytes)`` per record.

    ``payload_bytes`` excludes the type byte. A truncated final record -- which
    a trace stopped mid-write will have -- ends iteration rather than raising:
    the records before it are still good, and losing a whole capture to its
    last few bytes would be the wrong trade on capture day.
    """
    endian = _detect_endianness(data)
    offset = 0
    total = len(data)
    while offset + _HEADER_LEN <= total:
        length, secs, usecs = struct.unpack_from(endian + "III", data, offset)
        if length < _LEN_OVERHEAD + 1:
            raise PklgError(
                "record at offset %d declares length %d, below the %d-byte minimum"
                % (offset, length, _LEN_OVERHEAD + 1)
            )
        # `length` covers ts_secs, ts_usecs, the type byte and the payload, so
        # what remains after the 12-byte header is `length - 8` bytes: one type
        # byte then the payload.
        body_len = length - _LEN_OVERHEAD
        start = offset + _HEADER_LEN
        if start + body_len > total:
            return  # truncated tail
        yield (secs + usecs / 1_000_000.0, data[start], data[start + 1 : start + body_len])
        offset += length + 4


def encode_pklg(records, endian: str = ">") -> bytes:
    """Build a ``.pklg`` from ``(timestamp, type_byte, payload)`` tuples.

    Exists so the decoder can be tested without hardware, and so the format
    assumption above is written down as executable code rather than prose. Not
    used at runtime.
    """
    out = bytearray()
    for timestamp, type_byte, payload in records:
        secs = int(timestamp)
        usecs = int(round((timestamp - secs) * 1_000_000))
        length = _LEN_OVERHEAD + 1 + len(payload)
        out += struct.pack(endian + "III", length, secs, usecs)
        out += bytes([type_byte]) + bytes(payload)
    return bytes(out)


# MARK: - Capture-level decode

def decode_capture(data: bytes, flags=None, with_records: bool = False):
    """Decode a whole ``.pklg``. Returns ``(frames, handles, counts)``.

    With ``with_records`` the container-level records come back as a fourth
    element, so a caller can say what was in the file even when none of it was
    ATT -- which is the difference between "the container is broken" and "this
    capture has no GATT traffic in it". The actual annotation is
    ``decode_att.decode_events``; this wrapper only knows how to turn ``.pklg``
    bytes into the ``(timestamp, type_byte, payload)`` triples that function
    takes -- the whole point of the Android btsnoop pipeline's refactor.
    """
    records = list(iter_records(data))
    frames, handles, counts = decode_att.decode_events(records, flags=flags)
    if with_records:
        return frames, handles, counts, records
    return frames, handles, counts


# MARK: - CLI

def _self_test_capture() -> bytes:
    """A synthetic capture built from the golden vectors, for --self-test."""
    import crc16

    telemetry = bytes.fromhex(
        "01032C000001130000000004D203A4005A00140169000000000168"
        "000000000000000200030000001500120140039D3978")
    request = bytes.fromhex(crc16.make_command("03", decode_att.TELEMETRY_BLOCK, quantity=22))
    start_shot = bytes.fromhex(crc16.make_command("05", 0x0096, value="FF00"))
    ff55 = bytes.fromhex(crc16.ff55_frame("83", "01"))
    # One frame with a deliberately broken CRC, so the self-test proves the
    # loud path fires as well as the quiet one. A decoder that only ever
    # reports success is not evidence of anything.
    corrupt = bytearray(telemetry)
    corrupt[-1] ^= 0xFF
    records = []
    for index, (outbound, handle, payload) in enumerate(
        [
            (True, 0x002B, request),
            (False, 0x002D, telemetry),
            (True, 0x002B, start_shot),
            (False, 0x002D, ff55),
            (False, 0x002D, bytes(corrupt)),
        ]
    ):
        opcode = 0x52 if outbound else 0x1B
        pdu = bytes([opcode]) + struct.pack("<H", handle) + payload
        l2cap = struct.pack("<HH", len(pdu), 0x0004) + pdu
        acl = struct.pack("<HH", 0x0040 | (0x02 << 12), len(l2cap)) + l2cap
        records.append(
            (1000.0 + index * 0.25,
             PKT_SENT_ACL_DATA if outbound else PKT_RECV_ACL_DATA, acl))
    return encode_pklg(records)


def _main(argv):
    return decode_att.cli_main(argv, __doc__, decode_capture, _self_test_capture, "a .pklg path")


if __name__ == "__main__":
    raise SystemExit(_main(sys.argv[1:]))

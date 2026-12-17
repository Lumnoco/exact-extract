#!/usr/bin/env python3
"""Decode an Android ``btsnoop_hci.log`` capture into annotated Lita frames.

Standard library only. The second **front end** onto ``tools/decode_att.py``
 -- the first being ``tools/pklg_decode.py`` (macOS PacketLogger,
The PacketLogger capture pipeline). Same annotator, same Modbus/FF55/Bookoo classification, same report
format; only the container is different, and this module knows only that
container.

Why this exists: ``pklg_decode.py`` needs our own machine's radio in the room
(a Mac driving PacketLogger next to the Lita). A ``btsnoop_hci.log`` pulled
from an Android bugreport needs neither -- anyone with the machine and an
Android phone running the vendor app can produce one and send it, which is
the whole point of the Android btsnoop pipeline.

Getting a capture (Settings ▸ Developer options ▸ "Enable Bluetooth HCI snoop
log" ▸ ON, then reboot; ``adb bugreport``; unzip
``FS/data/misc/bluetooth/logs/btsnoop_hci.log``) is documented in
``a research note that is not in the public release``, including the version caveat: Android's
migration from the Fluoride Bluetooth stack to Gabeldorsche disabled btsnoop
on non-rooted production builds, so an *older* Android phone is more likely to
produce a log than a new one, and the emulator cannot produce one at all (no
Bluetooth radio, no host passthrough).

Written from the **public** btsnoop file format, not ported from any prior
art's parser (the prior-art licensing note; the licensing constraint is in
``docs/07-legal-safety.md``). The format itself -- magic, version, per-record
header shape, the direction/packet-type flag bits -- is a third-party fact
about a public container format, cross-checked here against two independent
open-source implementations that happen to agree with each other (BlueZ's
``BTSNOOP_EPOCH_OFFSET``/flag macros and Wireshark's ``wiretap/btsnoop.c``),
not copied from either.

Usage::

    python3 tools/btsnoop_decode.py btsnoop_hci.log
    python3 tools/btsnoop_decode.py btsnoop_hci.log --flags none  # the 10x check
    python3 tools/btsnoop_decode.py btsnoop_hci.log --raw         # every record
    python3 tools/btsnoop_decode.py --self-test                  # no file needed

⚠️ **Still unproven against a real capture.** No Android device has produced a
``btsnoop_hci.log`` for this project yet (the Android btsnoop pipeline was dropped to Medium for
exactly that reason). Every test in
``tools/test_btsnoop_decode.py`` runs against a *synthetic* fixture built from
the format spec below, by this module's own writer (``encode_btsnoop``). That
is the same asymmetry ``pklg_decode.py`` had before a real ``.pklg`` turned
up, called out the same way: it is the one thing a real capture must confirm,
and until one exists this module's container layer is a spec implementation,
not a proven one.

Container format (the public btsnoop spec -- see module docstring above for
sourcing)::

    File header, 16 bytes, all big-endian:
        u8[8]  identification pattern  b"btsnoop\\x00"
        u32    version number          1
        u32    datalink type           1002 (HCI UART / H4 -- what Android
                                        bugreports write; other values are
                                        refused rather than guessed at)

    Per-record header, 24 bytes, all big-endian:
        u32    original length         length of the packet as captured
        u32    included length         bytes actually stored here (<= original)
        u32    flags                   bit 0: 0 = sent (host->controller),
                                               1 = received (controller->host)
                                        bit 1: "data vs command/event" -- the
                                        spec says this is informational only
                                        for a datalink type (H4) that already
                                        encodes packet type in the data, which
                                        is why it is ignored below in favour of
                                        the H4 byte itself
        u32    cumulative drops        packets lost before this one
        u64    timestamp (us)          microseconds since 0000-01-01 00:00:00,
                                        Symbian's nominal-Gregorian epoch (see
                                        _BTSNOOP_TO_UNIX_EPOCH_OFFSET_US below)
        u8[included length]  packet data, H4-framed:
            u8  packet type   0x01 command, 0x02 ACL data, 0x03 SCO data,
                               0x04 event
            u8[]  the packet itself -- for ACL data this is exactly the
                  handle/flags + length + L2CAP payload that
                  tools/decode_att.iter_att_events already parses.
"""

from __future__ import annotations

import os
import struct
import sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))

import decode_att  # noqa: E402

__all__ = [
    "BtsnoopError",
    "iter_records",
    "encode_btsnoop",
    "decode_capture",
]


class BtsnoopError(ValueError):
    """Raised for a container that cannot be parsed at all."""


# MARK: - Container

BTSNOOP_MAGIC = b"btsnoop\x00"
_FILE_HEADER_LEN = 16
_RECORD_HEADER_LEN = 24

#: The only datalink type this module implements. 1001 (H1), 1003 (BCSP) and
#: 1004 (H5) exist in the format but no known Android build writes them, and a
#: capture that hit one deserves a clear error rather than a silent misparse.
DATALINK_H4 = 1002

# H4 is the serial HCI framing: every packet on the wire starts with a
# one-byte type indicator. This is a Bluetooth Core Specification constant,
# not a btsnoop-specific one -- the same four values appear in every HCI UART
# transport implementation.
H4_COMMAND = 0x01
H4_ACL_DATA = 0x02
H4_SCO_DATA = 0x03
H4_EVENT = 0x04

#: Packet-flags bit 0. Per the spec, direction is relative to the host: 0 =
#: sent (host -> controller, i.e. the phone writing to its own BT chip, which
#: is how an outbound ATT write leaves), 1 = received (controller -> host,
#: which is how an inbound notification arrives). Verified against both
#: BlueZ's naming (`KHciLoggerControllerToHost = 0x00000001`) and Wireshark's
#: dissector -- getting this bit backwards would swap every WRITE for a NOTIFY
#: and vice versa, silently, which is exactly the class of mistake this
#: project has been burned by before ('s offset-zero miss).
_DIRECTION_RECEIVED = 0x00000001

_TYPE_BYTE_BY_H4 = {
    (H4_ACL_DATA, False): decode_att.PKT_SENT_ACL_DATA,
    (H4_ACL_DATA, True): decode_att.PKT_RECV_ACL_DATA,
    (H4_SCO_DATA, False): decode_att.PKT_SENT_SCO_DATA,
    (H4_SCO_DATA, True): decode_att.PKT_RECV_SCO_DATA,
    (H4_COMMAND, False): decode_att.PKT_HCI_COMMAND,
    (H4_COMMAND, True): decode_att.PKT_HCI_COMMAND,   # commands are always sent
    (H4_EVENT, False): decode_att.PKT_HCI_EVENT,      # events are always received
    (H4_EVENT, True): decode_att.PKT_HCI_EVENT,
}
#: The inverse, for encode_btsnoop -- built from the same table so the two
#: directions of the mapping cannot drift apart from each other.
_H4_BY_TYPE_BYTE = {
    decode_att.PKT_SENT_ACL_DATA: (H4_ACL_DATA, False),
    decode_att.PKT_RECV_ACL_DATA: (H4_ACL_DATA, True),
    decode_att.PKT_SENT_SCO_DATA: (H4_SCO_DATA, False),
    decode_att.PKT_RECV_SCO_DATA: (H4_SCO_DATA, True),
    decode_att.PKT_HCI_COMMAND: (H4_COMMAND, False),
    decode_att.PKT_HCI_EVENT: (H4_EVENT, True),
}

# btsnoop's timestamp is microseconds since midnight, 1 January 0000 AD,
# "nominal Gregorian" per the format spec -- not the ordinary Unix epoch. The
# obvious way to get this constant is a proleptic-Gregorian day count (year
# 0000 is a leap year under the `%400==0` rule, so it is 719528 days before
# 1970-01-01), which gives 62167219200000000. That is NOT what real btsnoop
# writers use: BlueZ's `BTSNOOP_EPOCH_OFFSET` (0000->2000) combined with the
# ordinary 1970->2000 constant (946684800 s), and Wireshark's `KUnixTimeBase`
# (wiretap/btsnoop.c) independently, both land on 62168256000000000 instead --
# 12 days later. The two real implementations agree with each other and
# disagree with the clean calendar derivation, so "year 0000" here evidently
# follows some historical (Symbian) convention rather than ISO 8601's
# proleptic Gregorian calendar. Two independent real tools are better evidence
# of what a capture actually contains than a from-scratch calendar would be,
# so this uses their figure.
#
# This offset is cosmetic, not load-bearing: every consumer of the yielded
# timestamp (decode_att.report, DecodedFrame.line) only ever takes a
# difference between two of them, and a constant offset cancels out of a
# difference exactly. Getting it wrong would misdate an absolute timestamp
# printed to a human; it would not misdecode a single frame.
_BTSNOOP_TO_UNIX_EPOCH_OFFSET_US = 62_168_256_000_000_000


def _read_file_header(data: bytes):
    if len(data) < _FILE_HEADER_LEN:
        raise BtsnoopError(
            "file is shorter than the %d-byte btsnoop file header" % _FILE_HEADER_LEN)
    magic = data[:8]
    if magic != BTSNOOP_MAGIC:
        raise BtsnoopError("missing btsnoop magic -- got %r, expected %r" % (magic, BTSNOOP_MAGIC))
    version, datalink = struct.unpack_from(">II", data, 8)
    if version != 1:
        raise BtsnoopError("unsupported btsnoop version %d (only version 1 is known)" % version)
    if datalink != DATALINK_H4:
        raise BtsnoopError(
            "unsupported datalink type %d -- only H4 (%d), what Android bugreports write, "
            "is implemented" % (datalink, DATALINK_H4))


def iter_records(data: bytes):
    """Yield ``(timestamp_seconds, type_byte, payload_bytes)`` per record.

    ``type_byte`` is translated into ``tools.decode_att``'s canonical PKT_*
    vocabulary (the same one ``pklg_decode.iter_records`` yields) so
    ``decode_att.decode_events`` needs no knowledge of which container it
    came from. ``payload_bytes`` has the leading H4 type-indicator byte
    stripped, so for an ACL record it starts with the connection handle/flags
    word -- byte-identical in shape to what ``pklg_decode.iter_records``
    yields for the same record type.

    Like ``pklg_decode.iter_records``, a truncated final record ends
    iteration rather than raising: a bugreport pulled off a phone mid-rotation
    should not lose every record before the cut, only the one at it.
    """
    _read_file_header(data)
    offset = _FILE_HEADER_LEN
    total = len(data)
    while offset + _RECORD_HEADER_LEN <= total:
        original_len, included_len, flags, _drops, timestamp_us = struct.unpack_from(
            ">IIIIQ", data, offset)
        if included_len > original_len:
            raise BtsnoopError(
                "record at offset %d has included_length %d > original_length %d"
                % (offset, included_len, original_len))
        start = offset + _RECORD_HEADER_LEN
        if start + included_len > total:
            return  # truncated tail, same tolerance as pklg_decode.iter_records
        packet = data[start : start + included_len]
        offset = start + included_len

        if not packet:
            continue
        h4_type = packet[0]
        payload = packet[1:]
        received = bool(flags & _DIRECTION_RECEIVED)
        type_byte = _TYPE_BYTE_BY_H4.get((h4_type, received))
        if type_byte is None:
            continue  # an H4 type this module has no use for (e.g. ISO data)
        timestamp = (timestamp_us - _BTSNOOP_TO_UNIX_EPOCH_OFFSET_US) / 1_000_000.0
        yield (timestamp, type_byte, payload)


def encode_btsnoop(records, datalink: int = DATALINK_H4) -> bytes:
    """Build a ``btsnoop_hci.log`` from ``(timestamp, type_byte, payload)`` tuples.

    Exists so the decoder can be tested without an Android device, and so the
    format assumption in the module docstring is written down as executable
    code rather than prose -- the same reason ``pklg_decode.encode_pklg``
    exists. Not used at runtime. ``type_byte`` must be one of the PKT_* values
    ``_H4_BY_TYPE_BYTE`` maps back to an H4 type; anything else (the
    PacketLogger-only record types such as PKT_NOTE) is meaningless for a
    btsnoop file and raises.
    """
    out = bytearray(BTSNOOP_MAGIC)
    out += struct.pack(">II", 1, datalink)
    for timestamp, type_byte, payload in records:
        try:
            h4_type, received = _H4_BY_TYPE_BYTE[type_byte]
        except KeyError:
            raise BtsnoopError(
                "record type 0x%02X has no btsnoop/H4 equivalent" % type_byte) from None
        packet = bytes([h4_type]) + bytes(payload)
        packet_flags = _DIRECTION_RECEIVED if received else 0
        timestamp_us = int(round(timestamp * 1_000_000)) + _BTSNOOP_TO_UNIX_EPOCH_OFFSET_US
        out += struct.pack(
            ">IIIIQ", len(packet), len(packet), packet_flags, 0, timestamp_us)
        out += packet
    return bytes(out)


# MARK: - Capture-level decode

def decode_capture(data: bytes, flags=None, with_records: bool = False):
    """Decode a whole ``btsnoop_hci.log``. Returns ``(frames, handles, counts)``.

    Mirrors ``pklg_decode.decode_capture`` exactly -- see that function's
    docstring. The only difference is which container-specific
    ``iter_records`` builds the ``(timestamp, type_byte, payload)`` triples;
    ``decode_att.decode_events`` does not know or care which one produced them.
    """
    records = list(iter_records(data))
    frames, handles, counts = decode_att.decode_events(records, flags=flags)
    if with_records:
        return frames, handles, counts, records
    return frames, handles, counts


# MARK: - CLI

def _self_test_capture() -> bytes:
    """A synthetic capture built from the golden vectors, for --self-test.

    Deliberately the same scenario as ``pklg_decode._self_test_capture``
    (same five frames, same golden telemetry vector, same injected CRC
    failure) so the two front ends' self-tests are directly comparable --
    divergent output from an identical scenario would itself be a bug.
    """
    import crc16

    telemetry = bytes.fromhex(
        "01032C000001130000000004D203A4005A00140169000000000168"
        "000000000000000200030000001500120140039D3978")
    request = bytes.fromhex(crc16.make_command("03", decode_att.TELEMETRY_BLOCK, quantity=22))
    start_shot = bytes.fromhex(crc16.make_command("05", 0x0096, value="FF00"))
    ff55 = bytes.fromhex(crc16.ff55_frame("83", "01"))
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
        l2cap = struct.pack("<HH", len(pdu), decode_att._ATT_CID) + pdu
        acl_payload = struct.pack("<HH", 0x0040 | (0x02 << 12), len(l2cap)) + l2cap
        records.append(
            (1000.0 + index * 0.25,
             decode_att.PKT_SENT_ACL_DATA if outbound else decode_att.PKT_RECV_ACL_DATA,
             acl_payload))
    return encode_btsnoop(records)


def _main(argv):
    return decode_att.cli_main(
        argv, __doc__, decode_capture, _self_test_capture, "a btsnoop_hci.log path")


if __name__ == "__main__":
    raise SystemExit(_main(sys.argv[1:]))

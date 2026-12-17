#!/usr/bin/env python3
"""The shared HCI-ACL -> L2CAP -> ATT -> Modbus/FF55 annotator.

Factored out of ``tools/pklg_decode.py``, which originally had this
layer built in and only one container in front of it -- a macOS PacketLogger
``.pklg``. The Android btsnoop pipeline adds a second container, Android's ``btsnoop_hci.log``
(``tools/btsnoop_decode.py``), and the whole point of that issue is that it
must be a second **front end** onto this module, not a second decoder: two
capture pipelines that quietly annotated Modbus frames differently would be
worse than one, because a divergence would look like a protocol finding.

So this module knows nothing about any capture *container*. It only knows
about the wire format everything downstream of a container agrees on:
``(timestamp_seconds, type_byte, payload)`` triples, where ``type_byte`` is
one of the ``PKT_*`` constants below and ``payload`` is the raw HCI packet
data for that record (for an ACL record, that means the packet starts with
the 4-byte connection-handle/flags word -- no container framing byte, no
transport-indicator byte). Both ``pklg_decode.iter_records`` and
``btsnoop_decode.iter_records`` translate their own container's framing into
exactly this shape before handing records here.

The per-protocol decoding below this layer is likewise **not** reimplemented:
Modbus CRC comes from ``tools/crc16.py``, telemetry from
``tools/decode_telemetry.py``, the settings blocks from
``tools/decode_settings.py``, and brew curves from ``tools/curve_codec.py``.
"""

from __future__ import annotations

import os
import struct
import sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))

import crc16  # noqa: E402
import decode_settings  # noqa: E402
import decode_telemetry  # noqa: E402

__all__ = [
    "PKT_HCI_COMMAND",
    "PKT_HCI_EVENT",
    "PKT_SENT_ACL_DATA",
    "PKT_RECV_ACL_DATA",
    "PKT_SENT_SCO_DATA",
    "PKT_RECV_SCO_DATA",
    "PKT_LMP_SEND",
    "PKT_LMP_RECV",
    "PKT_SYSLOG",
    "PKT_KERNEL",
    "PKT_KERNEL_DEBUG",
    "PKT_ERROR",
    "PKT_POWER",
    "PKT_NOTE",
    "PKT_CONFIG",
    "PKT_NEW_CONTROLLER",
    "AttEvent",
    "iter_att_events",
    "build_handle_map",
    "classify",
    "DecodedFrame",
    "decode_events",
    "LITA_SERVICE",
    "LITA_MODBUS_CHAR",
    "LITA_FF55_CHAR",
    "BOOKOO_NOTIFY_CHAR",
    "BOOKOO_WRITE_CHAR",
]


# MARK: - Canonical record-type vocabulary
#
# Lifted verbatim from PacketLogger's own enum (``wiretap/packetlogger.c``)
# because it already distinguishes everything a container needs to: ACL data
# has separate sent/received codes, so direction is folded into the type byte
# rather than carried as a second field. btsnoop encodes the same information
# differently -- one "ACL Data" H4 byte plus a separate direction flag -- and
# ``btsnoop_decode.iter_records`` translates into this vocabulary rather than
# this module learning btsnoop's shape. The PacketLogger-only record types
# (syslog, kernel, note, ...) simply never appear from a btsnoop capture.
PKT_HCI_COMMAND = 0x00
PKT_HCI_EVENT = 0x01
PKT_SENT_ACL_DATA = 0x02
PKT_RECV_ACL_DATA = 0x03
PKT_SENT_SCO_DATA = 0x08
PKT_RECV_SCO_DATA = 0x09
PKT_LMP_SEND = 0x0A
PKT_LMP_RECV = 0x0B
PKT_SYSLOG = 0xF7
PKT_KERNEL = 0xF8
PKT_KERNEL_DEBUG = 0xF9
PKT_ERROR = 0xFA
PKT_POWER = 0xFB
PKT_NOTE = 0xFC
PKT_CONFIG = 0xFD
PKT_NEW_CONTROLLER = 0xFE

_TYPE_NAMES = {
    PKT_HCI_COMMAND: "HCI cmd",
    PKT_HCI_EVENT: "HCI evt",
    PKT_SENT_ACL_DATA: "ACL tx",
    PKT_RECV_ACL_DATA: "ACL rx",
    PKT_SENT_SCO_DATA: "SCO tx",
    PKT_RECV_SCO_DATA: "SCO rx",
    PKT_LMP_SEND: "LMP tx",
    PKT_LMP_RECV: "LMP rx",
    PKT_SYSLOG: "syslog",
    PKT_KERNEL: "kernel",
    PKT_KERNEL_DEBUG: "kdebug",
    PKT_ERROR: "error",
    PKT_POWER: "power",
    PKT_NOTE: "note",
    PKT_CONFIG: "config",
    PKT_NEW_CONTROLLER: "new controller",
}


# MARK: - HCI ACL -> L2CAP -> ATT

_ATT_CID = 0x0004
_PB_CONTINUATION = 0x01

ATT_OPCODES = {
    0x01: "ERROR_RSP",
    0x02: "MTU_REQ",
    0x03: "MTU_RSP",
    0x04: "FIND_INFO_REQ",
    0x05: "FIND_INFO_RSP",
    0x08: "READ_BY_TYPE_REQ",
    0x09: "READ_BY_TYPE_RSP",
    0x0A: "READ_REQ",
    0x0B: "READ_RSP",
    0x10: "READ_BY_GROUP_REQ",
    0x11: "READ_BY_GROUP_RSP",
    0x12: "WRITE_REQ",
    0x13: "WRITE_RSP",
    0x16: "PREPARE_WRITE_REQ",
    0x17: "PREPARE_WRITE_RSP",
    0x18: "EXEC_WRITE_REQ",
    0x19: "EXEC_WRITE_RSP",
    0x1B: "NOTIFY",
    0x1D: "INDICATE",
    0x1E: "CONFIRM",
    0x52: "WRITE_CMD",
    0xD2: "SIGNED_WRITE_CMD",
}

#: Opcodes that carry ``handle || value`` and therefore application payload.
_VALUE_OPCODES = {0x12: "WRITE_REQ", 0x1B: "NOTIFY", 0x1D: "INDICATE", 0x52: "WRITE_CMD"}


class AttEvent:
    """One ATT PDU, with the connection and direction it came from."""

    __slots__ = ("timestamp", "outbound", "connection", "opcode", "handle", "value", "raw")

    def __init__(self, timestamp, outbound, connection, opcode, handle, value, raw):
        self.timestamp = timestamp
        self.outbound = outbound
        self.connection = connection
        self.opcode = opcode
        self.handle = handle
        self.value = value
        self.raw = raw

    @property
    def name(self) -> str:
        return ATT_OPCODES.get(self.opcode, "ATT_0x%02X" % self.opcode)

    @property
    def arrow(self) -> str:
        return "→" if self.outbound else "←"

    def __repr__(self):
        return "AttEvent(%s %s handle=%s len=%d)" % (
            self.arrow,
            self.name,
            "None" if self.handle is None else "0x%04X" % self.handle,
            len(self.value),
        )


def iter_att_events(records):
    """Reassemble ACL fragments and yield :class:`AttEvent` for CID 4.

    L2CAP packets larger than one ACL fragment are rejoined per connection
    handle and direction. Anything that is not ATT is skipped silently; a
    capture is full of it. Container-agnostic: ``records`` is any iterable of
    ``(timestamp, type_byte, payload)``, whatever container produced it.
    """
    # (connection, outbound) -> [expected_total_len, bytearray]
    pending = {}
    for timestamp, type_byte, payload in records:
        if type_byte == PKT_SENT_ACL_DATA:
            outbound = True
        elif type_byte == PKT_RECV_ACL_DATA:
            outbound = False
        else:
            continue
        if len(payload) < 4:
            continue
        handle_flags, acl_len = struct.unpack_from("<HH", payload, 0)
        connection = handle_flags & 0x0FFF
        pb_flag = (handle_flags >> 12) & 0x03
        fragment = payload[4 : 4 + acl_len]
        key = (connection, outbound)

        if pb_flag == _PB_CONTINUATION:
            state = pending.get(key)
            if state is None:
                continue  # capture started mid-message
            state[1] += fragment
        else:
            if len(fragment) < 4:
                continue
            l2cap_len, cid = struct.unpack_from("<HH", fragment, 0)
            if cid != _ATT_CID:
                pending.pop(key, None)
                continue
            pending[key] = [l2cap_len, bytearray(fragment[4:])]

        state = pending.get(key)
        if state is None or len(state[1]) < state[0]:
            continue
        pdu = bytes(state[1][: state[0]])
        del pending[key]
        if not pdu:
            continue

        opcode = pdu[0]
        handle = None
        value = pdu[1:]
        if opcode in _VALUE_OPCODES and len(pdu) >= 3:
            (handle,) = struct.unpack_from("<H", pdu, 1)
            value = pdu[3:]
        yield AttEvent(timestamp, outbound, connection, opcode, handle, value, pdu)


def build_handle_map(events) -> dict:
    """Map characteristic value handles to UUID strings, where the capture says.

    Only populated when GATT discovery is inside the capture. It usually is not
    -- reconnecting to an already-bonded peripheral skips it -- which is why
    :func:`classify` identifies frames by *content* and treats this as a bonus.
    """
    handles = {}
    for event in events:
        if event.opcode == 0x05 and len(event.raw) >= 2:  # FIND_INFO_RSP
            fmt = event.raw[1]
            body = event.raw[2:]
            stride, size = (4, 2) if fmt == 1 else (18, 16)
            for offset in range(0, len(body) - stride + 1, stride):
                (handle,) = struct.unpack_from("<H", body, offset)
                handles[handle] = _uuid_string(body[offset + 2 : offset + 2 + size])
        elif event.opcode == 0x09 and len(event.raw) >= 2:  # READ_BY_TYPE_RSP
            stride = event.raw[1]
            body = event.raw[2:]
            if stride < 7:
                continue
            for offset in range(0, len(body) - stride + 1, stride):
                entry = body[offset : offset + stride]
                # Characteristic declaration: properties, value handle, UUID.
                (value_handle,) = struct.unpack_from("<H", entry, 3)
                handles[value_handle] = _uuid_string(entry[5:])
    return handles


def _uuid_string(raw: bytes) -> str:
    if len(raw) == 2:
        return "%04X" % struct.unpack("<H", raw)[0]
    if len(raw) == 16:
        hexed = raw[::-1].hex().upper()
        return "%s-%s-%s-%s-%s" % (
            hexed[0:8], hexed[8:12], hexed[12:16], hexed[16:20], hexed[20:32])
    return raw.hex().upper()


# MARK: - Frame classification

#: The Lita's GATT map. Used to *label* handles when discovery is in
#: the capture; never to filter, because usually it is not.
LITA_SERVICE = "00010203-0405-0607-0809-0A0B0C0D1910"
# `…2B10` is full duplex: commands are written to it and Modbus responses
# notify back on it. `…2C10` notifies too, but only with FF55 module traffic.
# Naming them "write" and "notify" was the notify-subscription fix misconception, and on a real
# capture it would label every Modbus *response* as arriving on the write
# characteristic, which reads as a contradiction rather than as the fact it is.
LITA_MODBUS_CHAR = "00010203-0405-0607-0809-0A0B0C0D2B10"
LITA_FF55_CHAR = "00010203-0405-0607-0809-0A0B0C0D2C10"
BOOKOO_NOTIFY_CHAR = "FF11"
BOOKOO_WRITE_CHAR = "FF12"

_FUNCTION_NAMES = {
    0x01: "FC01 read coils",
    0x03: "FC03 read holding",
    0x05: "FC05 write coil",
    0x06: "FC06 write reg",
    0x10: "FC10 write regs",
}

#: Curve slot bases and length, corrected in the curve-encoding decode.
CURVE_SLOT_BASES = (0x0800, 0x0A00, 0x0BE8, 0x0DE8)
CURVE_SLOT_REGISTERS = 167

TELEMETRY_BLOCK = 0x057C
SETTINGS_BLOCK = 0x0183
MAIN_BLOCK = 0x0000


def _u16(raw: bytes, offset: int) -> int:
    return (raw[offset] << 8) | raw[offset + 1]


def _curve_slot(address: int):
    for index, base in enumerate(CURVE_SLOT_BASES, start=1):
        if base <= address < base + CURVE_SLOT_REGISTERS:
            return index, address - base
    return None


def classify(value: bytes, outbound: bool, flags=None) -> dict:
    """Identify one characteristic payload and decode as far as it will go.

    Returns a dict with at least ``kind`` and ``summary``. ``kind`` is one of
    ``modbus``, ``ff55``, ``bookoo``, ``crc-fail`` or ``unknown``.

    Identification is by **content**, not by handle. A capture that starts
    after GATT discovery -- which is the normal case when the phone reconnects
    to a bonded machine -- has no handle-to-UUID mapping in it at all, and the
    Modbus CRC is a far stronger discriminator than a handle would have been.
    """
    if not value:
        return {"kind": "unknown", "summary": "empty write", "loud": True}

    # FF55 belongs to the BLE module, not the machine, and carries an
    # 8-bit sum rather than a Modbus CRC.
    if len(value) >= 5 and value[0] == 0xFF and value[1] == 0x55:
        ok = crc16.check_ff55_frame(value)
        # The 0x80-0x8F family is accessory linking (scale/grinder list,
        # connect, disconnect; the scale-link check), and its meaning is in the payload, so
        # print the frame. So is an OUTBOUND 0x20: the host pushing a grind
        # size and speed to the Milo, rare and exactly
        # what a capture is for. The inbound 0x20 heartbeat is left short: it
        # is most of the traffic, and the Milo decoder reads it separately.
        wanted = 0x80 <= value[4] <= 0x8F or (outbound and value[4] == 0x20)
        payload = "  " + value.hex() if wanted else ""
        # The Milo's heartbeat (standing 0x0259, cmd 0x20, six u16 fields),
        # decoded in place so a capture shows the burrs travelling after a
        # push. Neutral names: f0 = gap in µm, f4 = motor bits over
        # mode index, f5 = speed in Linked mode (not on the presets).
        if not outbound and value[2:4] == b"\x02\x59" and value[4] == 0x20 and len(value) >= 20:
            f = [int.from_bytes(value[7 + 2 * i:9 + 2 * i], "big") for i in range(6)]
            payload = ("  milo f0=%d f1=%d f2=%d f3=%d f4=0x%04X f5=%d" % tuple(f))
        return {
            "kind": "ff55",
            "summary": "FF55 module frame, sub-code %02X%s%s"
            % (value[4], payload, "" if ok else "  ⚠ CHECKSUM BAD"),
            "loud": not ok,
        }

    # Bookoo: 20-byte 03 0B weight report, or a 03 0A/0D/0F event. XOR checksum.
    if len(value) >= 2 and value[0] == 0x03 and value[1] in (0x0A, 0x0B, 0x0D, 0x0F):
        xor = 0
        for byte in value[:-1]:
            xor ^= byte
        ok = xor == value[-1]
        return {
            "kind": "bookoo",
            "summary": "Bookoo %02X%02X frame, %dB%s"
            % (value[0], value[1], len(value), "" if ok else "  ⚠ CHECKSUM BAD"),
            "loud": not ok,
        }

    if len(value) >= 5 and value[0] == 0x01 and value[1] in _FUNCTION_NAMES:
        if not crc16.check_frame(value):
            return {
                "kind": "crc-fail",
                "summary": "looks like Modbus FC%02X but the CRC does not validate"
                % value[1],
                "loud": True,
            }
        return _describe_modbus(value, outbound, flags)

    return {
        "kind": "unknown",
        "summary": "unrecognised %dB payload" % len(value),
        "loud": True,
    }


def _describe_modbus(frame: bytes, outbound: bool, flags) -> dict:
    """Decode a CRC-valid Modbus frame. Requests and responses differ in shape."""
    function = frame[1]
    result = {"kind": "modbus", "function": function, "loud": False}

    if outbound:
        # App -> machine. Every request carries its address in bytes 2-3.
        address = _u16(frame, 2)
        result["address"] = address
        if function in (0x01, 0x03):
            quantity = _u16(frame, 4)
            result["quantity"] = quantity
            result["summary"] = "%s %d @ 0x%04X%s" % (
                _FUNCTION_NAMES[function], quantity, address, _name_block(address))
        elif function == 0x05:
            value = _u16(frame, 4)
            result["summary"] = "%s 0x%04X ← %s" % (
                _FUNCTION_NAMES[function], address,
                "ON" if value == 0xFF00 else "OFF" if value == 0x0000 else "0x%04X" % value)
        elif function == 0x06:
            result["summary"] = "%s 0x%04X ← %d" % (
                _FUNCTION_NAMES[function], address, _u16(frame, 4))
        elif function == 0x10 and len(frame) >= 9:
            quantity = _u16(frame, 4)
            registers = [
                _u16(frame, 7 + 2 * i) for i in range(min(quantity, (len(frame) - 9) // 2))
            ]
            result["quantity"] = quantity
            result["registers"] = registers
            slot = _curve_slot(address)
            note = ""
            if slot:
                note = "  curve slot %d, registers %d-%d" % (
                    slot[0], slot[1], slot[1] + quantity - 1)
            # Print the VALUES, not just the shape. The hardware capture sessions: an FC10 request is
            # the only place the app's own encoding of a brew curve is visible,
            # and it is ground truth for our encoder in a way no amount of
            # reading the app's code can be. Withholding the payload made the
            # single most informative frame in a capture render as its length.
            values = " ".join(str(v) for v in registers)
            result["summary"] = "%s %d @ 0x%04X%s%s\n              val  %s" % (
                _FUNCTION_NAMES[function], quantity, address, _name_block(address),
                note, values)
        else:
            result["summary"] = "%s @ 0x%04X" % (_FUNCTION_NAMES[function], address)
        return result

    # Machine -> app. FC03/FC01 responses do NOT echo the address, so a block
    # can only be named by the request that preceded it -- the caller pairs
    # them. Echo responses (FC05/06/10) do carry it.
    if function in (0x01, 0x03):
        byte_count = frame[2]
        result["byte_count"] = byte_count
        if function == 0x03:
            registers = [_u16(frame, 3 + 2 * i) for i in range(byte_count // 2)]
            result["registers"] = registers
            result["summary"] = "FC03 response, %d registers" % len(registers)
            telemetry = _try_telemetry(frame, flags)
            if telemetry:
                result["telemetry"] = telemetry
                result["summary"] = "FC03 response, %d registers  %s" % (
                    len(registers), telemetry)
        else:
            result["summary"] = "FC01 response, %d bytes of coils" % byte_count
    elif function in (0x05, 0x06):
        address = _u16(frame, 2)
        result["address"] = address
        result["summary"] = "FC%02X echo 0x%04X = %d" % (function, address, _u16(frame, 4))
    elif function == 0x10:
        address = _u16(frame, 2)
        result["address"] = address
        result["summary"] = "FC10 echo %d registers from 0x%04X" % (_u16(frame, 4), address)
    else:
        result["summary"] = "FC%02X response" % function
    return result


def _name_block(address: int) -> str:
    if address == TELEMETRY_BLOCK:
        return "  (telemetry)"
    if address == SETTINGS_BLOCK:
        return "  (settings block 2)"
    if address == MAIN_BLOCK:
        return "  (main settings)"
    slot = _curve_slot(address)
    if slot:
        return "  (curve slot %d)" % slot[0]
    return ""


def _try_telemetry(frame: bytes, flags):
    """Decode a 20/22-register FC03 response as telemetry, or return None.

    Inherits the vendor's own ambiguity: it dispatches on length alone, so any
    20- or 22-register read of another block lands here too. Reported, not
    hidden -- pairing against the request is what disambiguates it.
    """
    byte_count = frame[2]
    if byte_count // 2 not in (20, 22):
        return None
    try:
        decoded = decode_telemetry.decode_frame(frame, flags=flags)
    except decode_telemetry.DecodeError:
        return None
    time = decoded.get("tTime")
    return "t=%s brew=%.1f steam=%.1f %.1fbar flow=%.1f w=%.1fg%s" % (
        "—" if time is None else "%.1fs" % time,
        decoded.get("temperatureBrew", 0.0),
        decoded.get("temperatureSteam", 0.0),
        decoded.get("pbar", 0.0),
        decoded.get("tflow", 0.0),
        decoded.get("tweight", 0.0),
        "  ⚠ warn %d" % decoded["warnNum"] if decoded.get("warnNum") else "",
    )


# MARK: - Capture-level decode

class DecodedFrame:
    """One application payload, with what it turned out to be."""

    __slots__ = ("timestamp", "outbound", "handle", "uuid", "value", "info", "request")

    def __init__(self, timestamp, outbound, handle, uuid, value, info, request=None):
        self.timestamp = timestamp
        self.outbound = outbound
        self.handle = handle
        self.uuid = uuid
        self.value = value
        self.info = info
        self.request = request

    @property
    def loud(self) -> bool:
        return bool(self.info.get("loud"))

    def line(self, start) -> str:
        arrow = "→" if self.outbound else "←"
        where = "h=0x%04X" % self.handle if self.handle is not None else "h=?"
        if self.uuid:
            where += " %s" % _short_uuid(self.uuid)
        summary = self.info["summary"]
        # A response only becomes meaningful next to the request it answers.
        if self.request is not None and "address" in self.request:
            summary += "   [answers 0x%04X]" % self.request["address"]
        return "[%9.3f] %s %-22s %s" % (self.timestamp - start, arrow, where, summary)


def _short_uuid(uuid: str) -> str:
    if uuid == LITA_MODBUS_CHAR:
        return "lita-modbus"
    if uuid == LITA_FF55_CHAR:
        return "lita-ff55"
    if uuid == BOOKOO_NOTIFY_CHAR:
        return "bookoo-notify"
    if uuid == BOOKOO_WRITE_CHAR:
        return "bookoo-write"
    return uuid


def decode_events(records, flags=None):
    """Decode ``(timestamp, type_byte, payload)`` records. Returns
    ``(frames, handles, counts)``.

    This is the container-agnostic core: everything a capture front end needs
    to do to its own container is produce this triple shape (see the module
    docstring). ``pklg_decode.decode_capture`` and
    ``btsnoop_decode.decode_capture`` are the thin, container-specific
    wrappers that call ``iter_records`` for their own format and then this.
    """
    events = list(iter_att_events(records))
    handles = build_handle_map(events)

    frames = []
    counts = {}
    pending_request = {}
    for event in events:
        if event.opcode not in _VALUE_OPCODES:
            continue
        info = classify(event.value, event.outbound, flags=flags)
        request = None
        if event.outbound:
            if info.get("kind") == "modbus":
                pending_request[event.connection] = info
        else:
            # Only a Modbus response answers a Modbus request. An FF55 frame
            # is the module talking about itself and pairing it with
            # whatever was last sent to the machine invents a relationship.
            if info.get("kind") == "modbus":
                request = pending_request.pop(event.connection, None)
            # Name the block a bare FC03 response cannot name itself.
            if (
                request is not None
                and info.get("kind") == "modbus"
                and "registers" in info
                and "telemetry" not in info
            ):
                extra = _decode_named_block(request.get("address"), event.value)
                if extra:
                    info["summary"] += "  " + extra
        counts[info["kind"]] = counts.get(info["kind"], 0) + 1
        frames.append(
            DecodedFrame(
                event.timestamp, event.outbound, event.handle,
                handles.get(event.handle), event.value, info, request))
    return frames, handles, counts


def _decode_named_block(address, frame: bytes):
    """Decode an FC03 response whose block we know from the paired request."""
    if address is None:
        return None
    if address in (SETTINGS_BLOCK, MAIN_BLOCK):
        block = "0x0183" if address == SETTINGS_BLOCK else "0x0000"
        try:
            decoded = decode_settings.decode_frame(frame, block=block)
        except (decode_settings.DecodeError, KeyError, ValueError):
            return None
        if not decoded:
            return None
        named = ", ".join("%s=%s" % (k, decoded[k]) for k in sorted(decoded)[:6])
        return "(%s) %s%s" % (block, named, " …" if len(decoded) > 6 else "")
    slot = _curve_slot(address)
    if slot:
        return "(curve slot %d)" % slot[0]
    return None


# MARK: - Reporting (shared by both front ends' CLIs)

def report(frames, handles, counts, show_all: bool, flags, records=None) -> str:
    out = []
    if records is not None and (show_all or not frames):
        out.append(record_summary(records))
        out.append("")
    if not frames:
        # Distinguish the two reasons hard: they need opposite actions, and the
        # old message conflated them.
        if records:
            out.append(
                "No ATT writes or notifications in this capture — but %d records parsed\n"
                "cleanly and consumed the whole file, so THE CONTAINER IS FINE. This trace\n"
                "simply carries no GATT traffic; a Mac-side or preamble-only capture looks\n"
                "exactly like this. For Lita frames you need a trace with the phone talking\n"
                "to the machine." % len(records))
        else:
            out.append(
                "No records parsed at all — the container layout is wrong.\n"
                "Send the first 64 bytes (xxd -l 64 <file>) and see the module docstring.")
        return "\n".join(out)
    start = frames[0].timestamp
    out.append("telemetry flags: %s" % describe_flags(flags))
    out.append("  ASSUMED, not read from the machine; every scaled field depends on them")
    if handles:
        out.append("handles from GATT discovery in this capture:")
        for handle in sorted(handles):
            out.append("  0x%04X  %s" % (handle, _short_uuid(handles[handle])))
    else:
        out.append("no GATT discovery in this capture — frames identified by content")
    out.append("")
    for frame in frames:
        if show_all or frame.info["kind"] != "unknown" or frame.loud:
            out.append(frame.line(start))
    out.append("")
    out.append("%d application frames: %s" % (
        len(frames), ", ".join("%s %d" % (k, counts[k]) for k in sorted(counts))))
    # Never let a bad frame scroll past unremarked; a silent drop on capture day
    # is a finding lost.
    loud = [f for f in frames if f.loud]
    if loud:
        out.append("")
        out.append("⚠ %d frame(s) failed a checksum or matched no known shape:" % len(loud))
        for frame in loud:
            out.append("  [%9.3f] %s" % (frame.timestamp - start, frame.value.hex().upper()))
    else:
        out.append("no checksum failures, no unrecognised shapes")
    return "\n".join(out)


def record_summary(records) -> str:
    """What the container layer saw, independent of whether any of it was ATT."""
    if not records:
        return "container: no records parsed"
    counts = {}
    for _timestamp, type_byte, _payload in records:
        counts[type_byte] = counts.get(type_byte, 0) + 1
    lines = ["container: %d records" % len(records)]
    for type_byte in sorted(counts):
        lines.append(
            "  0x%02X  %-16s %d"
            % (type_byte, _TYPE_NAMES.get(type_byte, "?"), counts[type_byte]))
    # The banner records name the host and its radio, which is worth having in
    # the notes file beside every capture. PacketLogger-only (PKT_NOTE/CONFIG);
    # a btsnoop capture never has these, so this loop simply finds nothing.
    for _timestamp, type_byte, payload in records[:12]:
        if type_byte in (PKT_NOTE, PKT_CONFIG):
            text = payload.split(b"\x00")[0].decode("ascii", "replace").strip()
            if text:
                lines.append("  %-6s %s" % (_TYPE_NAMES.get(type_byte, "?"), text))
    return "\n".join(lines)


def describe_flags(flags) -> str:
    effective = dict(decode_telemetry.DEFAULT_FLAGS)
    if flags:
        effective.update(flags)
    return " ".join("%s=%s" % (k, "on" if v else "off") for k, v in sorted(effective.items()))


def cli_main(argv, doc: str, decode_capture, self_test_capture, path_hint: str) -> int:
    """The CLI shell shared by both front ends.

    ``--flags``/``--raw``/``--self-test`` mean the same thing whether the
    container is a ``.pklg`` or a btsnoop log; only ``decode_capture`` (which
    already knows its own container's ``iter_records``) and
    ``self_test_capture`` differ per front end. Duplicating this loop per
    front end was tried in an earlier draft of the Android btsnoop pipeline and was exactly the
    kind of shared logic the issue asks not to fork.
    """
    if not argv or argv[0] in ("-h", "--help"):
        print(doc)
        return 0

    flags = None
    show_all = False
    path = None
    self_test = False
    index = 0
    while index < len(argv):
        argument = argv[index]
        if argument == "--flags":
            index += 1
            spec = argv[index] if index < len(argv) else ""
            if spec == "none":
                flags = {key: False for key in decode_telemetry.DEFAULT_FLAGS}
            elif spec == "default":
                flags = None
            else:
                names = {token.strip() for token in spec.split(",") if token.strip()}
                unknown = names - set(decode_telemetry.DEFAULT_FLAGS)
                if unknown:
                    print("unknown flag(s): %s" % ", ".join(sorted(unknown)), file=sys.stderr)
                    print("known: %s" % ", ".join(sorted(decode_telemetry.DEFAULT_FLAGS)),
                          file=sys.stderr)
                    return 2
                flags = {key: key in names for key in decode_telemetry.DEFAULT_FLAGS}
        elif argument == "--raw":
            show_all = True
        elif argument == "--self-test":
            self_test = True
        elif argument.startswith("-"):
            print("unknown option %s" % argument, file=sys.stderr)
            return 2
        else:
            path = argument
        index += 1

    if self_test:
        data = self_test_capture()
        print("synthetic capture, %d bytes — container round-trips this module's writer" % len(data))
        print("this proves self-consistency ONLY; run against a real trace before relying on it")
        print("")
    elif path is None:
        print("give %s, or --self-test" % path_hint, file=sys.stderr)
        return 2
    else:
        with open(path, "rb") as handle:
            data = handle.read()

    try:
        frames, handles, counts, records = decode_capture(data, flags=flags, with_records=True)
    except ValueError as error:
        print("could not parse the container: %s" % error, file=sys.stderr)
        return 1
    print(report(frames, handles, counts, show_all, flags, records))
    return 0

#!/usr/bin/env python3
"""Tests for the PacketLogger capture decoder.

Run from the worktree root::

    python3 -m unittest discover -s tools -p 'test_*.py' -t .

Note what these tests can and cannot prove. The ATT, Modbus and telemetry
layers are checked against real fixtures — the golden telemetry frame is the
same one in ``tests/vectors/telemetry-057c.json``. The *container* layer is
checked only against this module's own writer, because no real ``.pklg``
exists yet. That asymmetry is deliberate and is called out in the module
docstring; it is the one thing a real capture must confirm.

The ATT-and-above fixtures (``att_pdu``, ``acl``, the golden telemetry vector)
now live in ``tools/att_fixtures.py``, shared with
``tools/test_btsnoop_decode.py`` -- both suites exercise the same annotator
through the same raw bytes, so a divergence between the two front ends would
show up as a real test failure rather than being invisible because each suite
quietly built its own slightly-different fixture.
"""

import os
import struct
import sys
import unittest

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))

import crc16  # noqa: E402
import pklg_decode  # noqa: E402
from att_fixtures import CONNECTION, TELEMETRY_22, acl, att_pdu  # noqa: E402
from pklg_decode import (  # noqa: E402
    PKT_HCI_EVENT,
    PKT_RECV_ACL_DATA,
    PKT_SENT_ACL_DATA,
    PklgError,
    build_handle_map,
    classify,
    decode_capture,
    encode_pklg,
    iter_att_events,
    iter_records,
)

# The first 24 bytes of a REAL PacketLogger trace (macOS 27.0, BCM_4387),
# captured 2026-09-01 and decoded successfully. This is the only fixture here
# that Apple's tool produced rather than our own writer, so it is the one that
# actually proves the container layout. Header: length word 0x00010000 as
# big-endian -- upper 16 bits set, lower 16 clear -- which is packetlogger.c's
# byte-swapped signature; read little-endian it is 256. Type byte 0xFC = NOTE.
REAL_HEADER = bytes.fromhex(
    "00010000D9DA966A04CD0400FC4F5320582056657273696F6E2032372E302028")

# The first three records of a REAL **iOS** trace (iPhone17,2 on iOS 27.0,
# BCM_4399, PacketLogger ▸ File ▸ New iOS Trace), captured 2026-09-02.
#
# This is the fixture the PacketLogger capture pipeline was actually waiting on. `REAL_HEADER` above is a
# *macOS* trace, and the open question was whether PacketLogger writes the same
# container for a phone — same writer, so probably, but "probably" is not a
# claim the suite could make. It does: the full 144 KB file parses to 2831
# records and consumes to the byte.
#
# Note the length words here are plain little-endian (0x1c = 28) with none of
# the upper-16-set signature `REAL_HEADER` shows. That is not a different
# format — it is the same little-endian word, and the macOS trace only *looked*
# byte-swapped because 256 happens to put its only set bit in the upper half.
# A heuristic that treated the swap as a per-file format rather than an
# artefact of one value would get this file wrong.
#
# Deliberately truncated before the fourth record: that one is the phone's
# Bluetooth MAC, which does not belong in a repository.
IOS_HEADER = bytes.fromhex(
    "1c000000b33b986a90d00300fc50726f647563743a206950686f6e6531372c32"
    "28000000b33b986a90d00300fc4669726d776172652056657273696f6e3a2032"
    "342e312e3233332e313334322a000000b33b986a90d00300fc43686970736574"
    "3a2042434d5f343339392c205265766973696f6e3a20733d4332"
)


def capture(records):
    return encode_pklg(records)


class ContainerTests(unittest.TestCase):
    def test_round_trip_big_endian(self):
        data = capture([(100.5, PKT_SENT_ACL_DATA, b"\x01\x02\x03")])
        records = list(iter_records(data))
        self.assertEqual(len(records), 1)
        timestamp, type_byte, payload = records[0]
        self.assertAlmostEqual(timestamp, 100.5, places=5)
        self.assertEqual(type_byte, PKT_SENT_ACL_DATA)
        self.assertEqual(payload, b"\x01\x02\x03")

    def test_round_trip_byte_swapped(self):
        # packetlogger.c's heuristic: a byte-swapped length has its low 16 bits
        # clear. Only lengths that trip it are detectable, so use a big payload.
        payload = b"\xAB" * 0x1000
        data = encode_pklg([(1.0, PKT_HCI_EVENT, payload)], endian="<")
        records = list(iter_records(data))
        self.assertEqual(records[0][2], payload)

    def test_multiple_records_advance_correctly(self):
        data = capture(
            [
                (1.0, PKT_SENT_ACL_DATA, b"\xAA"),
                (2.0, PKT_RECV_ACL_DATA, b"\xBB\xCC"),
                (3.0, PKT_HCI_EVENT, b""),
            ]
        )
        records = list(iter_records(data))
        self.assertEqual([r[2] for r in records], [b"\xAA", b"\xBB\xCC", b""])

    def test_truncated_tail_is_tolerated(self):
        # A trace stopped mid-write loses its last record, not the whole file.
        data = capture([(1.0, PKT_SENT_ACL_DATA, b"\xAA"), (2.0, PKT_SENT_ACL_DATA, b"\xBB")])
        records = list(iter_records(data[:-1]))
        self.assertEqual([r[2] for r in records], [b"\xAA"])

    def test_impossible_length_raises(self):
        with self.assertRaises(PklgError):
            list(iter_records(struct.pack(">III", 2, 0, 0)))

    def test_empty_file_raises(self):
        with self.assertRaises(PklgError):
            list(iter_records(b""))


class RealCaptureTests(unittest.TestCase):
    """Against bytes Apple's PacketLogger actually wrote.

    Everything else in ContainerTests round-trips our own writer, which proves
    self-consistency and nothing more. These do not.
    """

    def test_real_header_is_detected_as_byte_swapped(self):
        self.assertEqual(pklg_decode._detect_endianness(REAL_HEADER), "<")

    def test_real_header_parses_to_a_note_record(self):
        # Pad to the length the header declares so the record is complete.
        data = REAL_HEADER + bytes(256 + 4 - len(REAL_HEADER))
        records = list(iter_records(data))
        self.assertEqual(len(records), 1)
        _timestamp, type_byte, payload = records[0]
        self.assertEqual(type_byte, pklg_decode.PKT_NOTE)
        self.assertEqual(len(payload), 256 - 8 - 1)
        self.assertTrue(payload.startswith(b"OS X Version 27.0 ("))

    def test_a_capture_with_no_att_says_the_container_is_fine(self):
        # The failure mode this cost us once already: a preamble-only trace
        # read as "the layout may be wrong" when the layout was right.
        data = REAL_HEADER + bytes(256 + 4 - len(REAL_HEADER))
        frames, handles, counts, records = decode_capture(data, with_records=True)
        self.assertEqual(frames, [])
        self.assertEqual(len(records), 1)
        report = pklg_decode._report(frames, handles, counts, False, None, records)
        self.assertIn("THE CONTAINER IS FINE", report)
        self.assertIn("note", report)

    def test_no_records_at_all_says_the_layout_is_wrong(self):
        report = pklg_decode._report([], {}, {}, False, None, [])
        self.assertIn("container layout is wrong", report)

    def test_a_real_ios_trace_parses_to_its_three_banner_notes(self):
        # The claim the PacketLogger capture pipeline could not previously make: PacketLogger's *iOS*
        # trace uses the same container as its macOS one. Same writer, so it
        # was always likely — but the whole point of this issue is that the
        # capture pipeline must be known-good before the machine is in the
        # room, not debugged during the session.
        records = list(iter_records(IOS_HEADER))

        self.assertEqual(len(records), 3)
        payloads = [payload for _timestamp, _type, payload in records]
        self.assertTrue(payloads[0].startswith(b"Product: iPhone17,2"))
        self.assertTrue(payloads[1].startswith(b"Firmware Version:"))
        self.assertTrue(payloads[2].startswith(b"Chipset: BCM_4399"))
        for _timestamp, type_byte, _payload in records:
            self.assertEqual(type_byte, pklg_decode.PKT_NOTE)

    def test_the_ios_length_word_needs_no_byte_swap(self):
        # The macOS fixture only *looks* byte-swapped because its one length
        # (256) puts its only set bit in the upper half. Here the lengths are
        # small and plainly little-endian. A detector that had learned "iOS and
        # macOS use different endianness" from the first file would mis-read
        # this one, so both are pinned.
        self.assertEqual(pklg_decode._detect_endianness(IOS_HEADER), "<")

    def test_an_ios_trace_with_no_gatt_traffic_blames_the_capture_not_the_layout(self):
        # 2831 records parsed and the whole file consumed, with zero ATT. That
        # is a capture taken while nothing was talking — not a broken parser.
        # Saying so is the fix made after the first macOS run pointed at the
        # one thing that was fine.
        frames, handles, counts, records = decode_capture(IOS_HEADER, with_records=True)

        self.assertEqual(frames, [])
        self.assertEqual(len(records), 3)
        report = pklg_decode._report(frames, handles, counts, False, None, records)
        self.assertIn("THE CONTAINER IS FINE", report)


class AttTests(unittest.TestCase):
    def _events(self, fragments):
        return list(iter_att_events(iter_records(capture(fragments))))

    def test_write_command_carries_handle_and_value(self):
        pdu = att_pdu(0x52, 0x002B, TELEMETRY_22)
        events = self._events([(1.0, PKT_SENT_ACL_DATA, acl(pdu))])
        self.assertEqual(len(events), 1)
        self.assertTrue(events[0].outbound)
        self.assertEqual(events[0].name, "WRITE_CMD")
        self.assertEqual(events[0].handle, 0x002B)
        self.assertEqual(events[0].value, TELEMETRY_22)

    def test_notification_is_inbound(self):
        pdu = att_pdu(0x1B, 0x002D, b"\x01\x02")
        events = self._events([(1.0, PKT_RECV_ACL_DATA, acl(pdu))])
        self.assertFalse(events[0].outbound)
        self.assertEqual(events[0].name, "NOTIFY")

    def test_fragmented_l2cap_is_reassembled(self):
        # The case that matters: a 167-register curve write does not fit one
        # ACL fragment, and a decoder that ignores PB flags silently truncates.
        pdu = att_pdu(0x52, 0x002B, bytes(range(256)) * 2)
        whole = acl(pdu)
        head, tail = whole[:4] + whole[4:40], whole[40:]
        head = struct.pack("<HH", CONNECTION | (0x02 << 12), len(head) - 4) + head[4:]
        continuation = struct.pack("<HH", CONNECTION | (0x01 << 12), len(tail)) + tail
        events = self._events(
            [(1.0, PKT_SENT_ACL_DATA, head), (1.1, PKT_SENT_ACL_DATA, continuation)]
        )
        self.assertEqual(len(events), 1)
        self.assertEqual(events[0].value, bytes(range(256)) * 2)

    def test_orphan_continuation_is_dropped(self):
        # A capture that starts mid-message must not emit a half PDU.
        tail = struct.pack("<HH", CONNECTION | (0x01 << 12), 3) + b"\x01\x02\x03"
        self.assertEqual(self._events([(1.0, PKT_SENT_ACL_DATA, tail)]), [])

    def test_non_att_channel_is_ignored(self):
        pdu = att_pdu(0x52, 0x002B, b"\x01")
        events = self._events([(1.0, PKT_SENT_ACL_DATA, acl(pdu, cid=0x0006))])
        self.assertEqual(events, [])

    def test_non_acl_records_are_ignored(self):
        self.assertEqual(self._events([(1.0, PKT_HCI_EVENT, b"\x0E\x04\x01")]), [])

    def test_handle_map_from_find_information_response(self):
        uuid = bytes.fromhex("00010203040506070809" + "0A0B0C0D2B10")[::-1]
        body = bytes([0x05, 0x02]) + struct.pack("<H", 0x002B) + uuid
        events = list(
            iter_att_events(
                iter_records(capture([(1.0, PKT_RECV_ACL_DATA, acl(body))]))
            )
        )
        handles = build_handle_map(events)
        self.assertEqual(handles[0x002B], pklg_decode.LITA_MODBUS_CHAR)


class ClassifyTests(unittest.TestCase):
    # FF55 frames whose meaning is in the payload print it.
    @staticmethod
    def _ff55(standing, cmd, payload):
        body = bytes([0xFF, 0xFF]) if standing is None else standing.to_bytes(2, "big")
        frame = bytes([0xFF, 0x55]) + body + bytes([cmd]) + len(payload).to_bytes(2, "big") + payload
        return frame + bytes([sum(frame[1:]) & 0xFF])

    def test_an_accessory_list_reply_prints_its_payload(self):
        frame = bytes.fromhex("ff55ffff8b00020200e2")
        self.assertIn("ff55ffff8b00020200e2", classify(frame, outbound=False)["summary"])

    def test_a_milo_heartbeat_prints_its_six_fields(self):
        # 2026-09-27, 'milo linked 123-777 then 234-888.pklg': burrs travelling.
        frame = self._ff55(0x0259, 0x20, bytes.fromhex("00e2000300010258020a0378"))
        self.assertIn("milo f0=226 f1=3 f2=1 f3=600 f4=0x020A f5=888",
                      classify(frame, outbound=False)["summary"])

    def test_an_outbound_grind_push_prints_its_payload_and_the_heartbeat_does_not(self):
        push = self._ff55(0x0259, 0x20, bytes.fromhex("0000000000000000b40320"))
        self.assertIn(push.hex(), classify(push, outbound=True)["summary"])
        self.assertNotIn(push.hex(), classify(push, outbound=False)["summary"])

    def test_modbus_read_request(self):
        frame = bytes.fromhex(crc16.make_command("03", 0x057C, quantity=22))
        info = classify(frame, outbound=True)
        self.assertEqual(info["kind"], "modbus")
        self.assertEqual(info["address"], 0x057C)
        self.assertEqual(info["quantity"], 22)
        self.assertIn("telemetry", info["summary"])
        self.assertFalse(info.get("loud"))

    def test_modbus_coil_write_names_on_and_off(self):
        on = classify(bytes.fromhex(crc16.make_command("05", 0x0096, value="FF00")), True)
        off = classify(bytes.fromhex(crc16.make_command("05", 0x0096, value="0000")), True)
        self.assertIn("ON", on["summary"])
        self.assertIn("OFF", off["summary"])

    def test_curve_slot_is_named(self):
        frame = bytes.fromhex(
            crc16.make_command("10", 0x0800, quantity=2, data=[0x0001, 0x0002])
        )
        info = classify(frame, outbound=True)
        self.assertIn("curve slot 1", info["summary"])

    def test_telemetry_response_decodes_to_the_golden_values(self):
        info = classify(TELEMETRY_22, outbound=False)
        self.assertEqual(info["kind"], "modbus")
        self.assertIn("t=27.5s", info["telemetry"])
        self.assertIn("brew=93.2", info["telemetry"])
        self.assertIn("steam=123.4", info["telemetry"])
        self.assertIn("w=36.0g", info["telemetry"])

    def test_flags_change_the_decode_by_ten(self):
        # The single most expensive mistake available on capture day.
        legacy = {key: False for key in pklg_decode.decode_telemetry.DEFAULT_FLAGS}
        info = classify(TELEMETRY_22, outbound=False, flags=legacy)
        self.assertIn("t=275.0s", info["telemetry"])
        self.assertIn("w=0.0g", info["telemetry"])

    def test_bad_modbus_crc_is_loud(self):
        corrupt = bytearray(TELEMETRY_22)
        corrupt[-1] ^= 0xFF
        info = classify(bytes(corrupt), outbound=False)
        self.assertEqual(info["kind"], "crc-fail")
        self.assertTrue(info["loud"])

    def test_ff55_is_recognised_and_not_called_corruption(self):
        info = classify(bytes.fromhex(crc16.ff55_frame("83", "01")), outbound=False)
        self.assertEqual(info["kind"], "ff55")
        self.assertFalse(info["loud"])
        self.assertIn("83", info["summary"])

    def test_ff55_with_a_bad_sum_is_loud(self):
        frame = bytearray(bytes.fromhex(crc16.ff55_frame("83", "01")))
        frame[-1] ^= 0xFF
        info = classify(bytes(frame), outbound=False)
        self.assertEqual(info["kind"], "ff55")
        self.assertTrue(info["loud"])

    def test_bookoo_weight_frame(self):
        body = bytearray(b"\x03\x0b" + bytes(17))
        xor = 0
        for byte in body:
            xor ^= byte
        info = classify(bytes(body) + bytes([xor]), outbound=False)
        self.assertEqual(info["kind"], "bookoo")
        self.assertFalse(info["loud"])

    def test_unknown_payload_is_loud(self):
        info = classify(b"\x99\x88\x77", outbound=False)
        self.assertEqual(info["kind"], "unknown")
        self.assertTrue(info["loud"])

    def test_empty_payload_is_loud(self):
        self.assertTrue(classify(b"", outbound=True)["loud"])


class CaptureTests(unittest.TestCase):
    def test_self_test_capture_decodes_end_to_end(self):
        frames, _handles, counts = decode_capture(pklg_decode._self_test_capture())
        self.assertEqual(counts["modbus"], 3)
        self.assertEqual(counts["ff55"], 1)
        self.assertEqual(counts["crc-fail"], 1)

    def test_response_is_paired_with_its_request(self):
        request = bytes.fromhex(crc16.make_command("03", 0x057C, quantity=22))
        data = capture(
            [
                (1.0, PKT_SENT_ACL_DATA, acl(att_pdu(0x52, 0x002B, request))),
                (1.1, PKT_RECV_ACL_DATA, acl(att_pdu(0x1B, 0x002D, TELEMETRY_22))),
            ]
        )
        frames, _handles, _counts = decode_capture(data)
        self.assertIsNotNone(frames[1].request)
        self.assertEqual(frames[1].request["address"], 0x057C)
        self.assertIn("[answers 0x057C]", frames[1].line(frames[0].timestamp))

    def test_ff55_response_is_not_paired_with_a_modbus_request(self):
        # FF55 is the module talking about itself. Pairing it with
        # whatever was last sent to the machine invents a relationship.
        request = bytes.fromhex(crc16.make_command("05", 0x0096, value="FF00"))
        data = capture(
            [
                (1.0, PKT_SENT_ACL_DATA, acl(att_pdu(0x52, 0x002B, request))),
                (
                    1.1,
                    PKT_RECV_ACL_DATA,
                    acl(att_pdu(0x1B, 0x002D, bytes.fromhex(crc16.ff55_frame("83", "01")))),
                ),
            ]
        )
        frames, _handles, _counts = decode_capture(data)
        self.assertIsNone(frames[1].request)

    def test_settings_response_is_named_by_its_request(self):
        request = bytes.fromhex(crc16.make_command("03", 0x0183, quantity=16))
        response = bytes.fromhex(crc16.append_crc(b"\x01\x03\x20" + bytes(32)))
        data = capture(
            [
                (1.0, PKT_SENT_ACL_DATA, acl(att_pdu(0x52, 0x002B, request))),
                (1.1, PKT_RECV_ACL_DATA, acl(att_pdu(0x1B, 0x002D, response))),
            ]
        )
        frames, _handles, _counts = decode_capture(data)
        self.assertEqual(frames[1].request["address"], 0x0183)

    def test_empty_capture_reports_rather_than_crashing(self):
        frames, handles, counts = decode_capture(capture([(1.0, PKT_HCI_EVENT, b"\x0E")]))
        self.assertEqual(frames, [])
        self.assertEqual(handles, {})
        self.assertEqual(counts, {})


if __name__ == "__main__":
    unittest.main()

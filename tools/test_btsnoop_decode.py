#!/usr/bin/env python3
"""Tests for the Android btsnoop_hci.log capture decoder.

Run from the worktree root::

    python3 -m unittest discover -s tools -p 'test_*.py' -t .

⚠️ **No real capture backs any of this.** Every test below runs against a
*synthetic* fixture built by this module's own writer (``encode_btsnoop``),
from the public format spec (see ``tools/btsnoop_decode.py``'s module
docstring for how that spec was cross-checked). That is a strictly weaker
claim than ``tools/test_pklg_decode.py``'s ``RealCaptureTests``, which run
against bytes Apple's own PacketLogger produced -- self-consistency against
one's own writer proves the writer and reader agree with *each other*, not
that either agrees with what a real phone actually writes. The Android btsnoop pipeline was
dropped to Medium precisely because no Android device has produced
a log for this project yet. If one turns up, the first thing to add here is
a ``RealCaptureTests``-equivalent class, the same way the PacketLogger capture pipeline added one for
``pklg_decode.py`` once a real ``.pklg`` existed.

The ATT-and-above fixtures (``att_pdu``, ``acl``, the golden telemetry vector)
come from ``tools/att_fixtures.py``, shared with ``tools/test_pklg_decode.py``
-- see that module's docstring for why.
"""

import os
import struct
import sys
import unittest

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))

import btsnoop_decode  # noqa: E402
import crc16  # noqa: E402
import decode_att  # noqa: E402
from att_fixtures import CONNECTION, TELEMETRY_22, acl, att_pdu  # noqa: E402
from btsnoop_decode import (  # noqa: E402
    BtsnoopError,
    decode_capture,
    encode_btsnoop,
    iter_records,
)


def capture(records):
    return encode_btsnoop(records)


class ContainerTests(unittest.TestCase):
    def test_round_trip_sent_acl(self):
        data = capture([(100.5, decode_att.PKT_SENT_ACL_DATA, b"\x01\x02\x03")])
        records = list(iter_records(data))
        self.assertEqual(len(records), 1)
        timestamp, type_byte, payload = records[0]
        self.assertAlmostEqual(timestamp, 100.5, places=5)
        self.assertEqual(type_byte, decode_att.PKT_SENT_ACL_DATA)
        self.assertEqual(payload, b"\x01\x02\x03")

    def test_direction_flag_distinguishes_sent_from_received(self):
        # The single most consequential bit in the whole container: get this
        # backwards and every outbound write is reported as an inbound
        # notification and vice versa. Verified against two independent
        # implementations in the module docstring; pinned here so a future
        # edit cannot flip it back by accident.
        data = capture(
            [
                (1.0, decode_att.PKT_SENT_ACL_DATA, b"\xAA"),
                (2.0, decode_att.PKT_RECV_ACL_DATA, b"\xBB"),
            ]
        )
        records = list(iter_records(data))
        self.assertEqual(
            [(t, p) for _ts, t, p in records],
            [(decode_att.PKT_SENT_ACL_DATA, b"\xAA"), (decode_att.PKT_RECV_ACL_DATA, b"\xBB")],
        )

    def test_command_and_event_types_map_correctly(self):
        data = capture(
            [
                (1.0, decode_att.PKT_HCI_COMMAND, b"\x01\x02"),
                (2.0, decode_att.PKT_HCI_EVENT, b"\x0E\x04"),
            ]
        )
        records = list(iter_records(data))
        self.assertEqual([r[1] for r in records], [decode_att.PKT_HCI_COMMAND, decode_att.PKT_HCI_EVENT])

    def test_multiple_records_advance_correctly(self):
        data = capture(
            [
                (1.0, decode_att.PKT_SENT_ACL_DATA, b"\xAA"),
                (2.0, decode_att.PKT_RECV_ACL_DATA, b"\xBB\xCC"),
                (3.0, decode_att.PKT_SENT_ACL_DATA, b""),
            ]
        )
        records = list(iter_records(data))
        self.assertEqual([r[2] for r in records], [b"\xAA", b"\xBB\xCC", b""])

    def test_relative_timing_is_correct_regardless_of_the_epoch_offset(self):
        # The absolute epoch constant is cross-checked in EpochTests below, but
        # every real consumer (decode_att.report, DecodedFrame.line) only ever
        # takes a DIFFERENCE between two yielded timestamps. That difference
        # must be exactly right in seconds even if the epoch constant were
        # somehow wrong, because a wrong constant is a constant offset and
        # cancels out of a subtraction. This nails the scaling (raw units are
        # microseconds) independent of the epoch question entirely.
        data = capture(
            [
                (0.0, decode_att.PKT_SENT_ACL_DATA, b"\x01"),
                (2.5, decode_att.PKT_SENT_ACL_DATA, b"\x02"),
            ]
        )
        records = list(iter_records(data))
        self.assertAlmostEqual(records[1][0] - records[0][0], 2.5, places=6)

    def test_truncated_tail_is_tolerated(self):
        # A bugreport pulled mid-rotation loses its last record, not the whole
        # file -- matching pklg_decode.iter_records's behaviour deliberately.
        data = capture(
            [
                (1.0, decode_att.PKT_SENT_ACL_DATA, b"\xAA"),
                (2.0, decode_att.PKT_SENT_ACL_DATA, b"\xBB"),
            ]
        )
        records = list(iter_records(data[:-1]))
        self.assertEqual([r[2] for r in records], [b"\xAA"])

    def test_empty_file_raises(self):
        with self.assertRaises(BtsnoopError):
            list(iter_records(b""))

    def test_wrong_magic_raises(self):
        bad = b"not-btsnoop-magic" + struct.pack(">II", 1, btsnoop_decode.DATALINK_H4)
        with self.assertRaises(BtsnoopError):
            list(iter_records(bad))

    def test_unsupported_datalink_type_raises(self):
        # Real btsnoop files can declare H1/BCSP/H5 (1001/1003/1004). None is
        # known to come from an Android bugreport, and silently attempting to
        # parse one as H4 would misread every packet rather than fail loudly.
        bad = btsnoop_decode.BTSNOOP_MAGIC + struct.pack(">II", 1, 1001)
        with self.assertRaises(BtsnoopError):
            list(iter_records(bad))

    def test_included_length_exceeding_original_length_raises(self):
        header = btsnoop_decode.BTSNOOP_MAGIC + struct.pack(">II", 1, btsnoop_decode.DATALINK_H4)
        # original_length=1, included_length=5: an impossible claim.
        record = struct.pack(">IIIIQ", 1, 5, 0, 0, 0) + b"\x02ABCD"
        with self.assertRaises(BtsnoopError):
            list(iter_records(header + record))

    def test_byte_swapped_header_is_rejected_not_silently_misparsed(self):
        # btsnoop has no endianness heuristic the way .pklg does --
        # it is defined as always big-endian. A file whose file-header words
        # were written little-endian (the kind of mistake a hand-rolled writer
        # on the wrong platform could make) must not be quietly accepted: the
        # version field decodes to something other than 1 and the datalink
        # field decodes to garbage, so this should raise, not "succeed" with a
        # wrong interpretation of the bytes that follow.
        swapped_header = btsnoop_decode.BTSNOOP_MAGIC + struct.pack("<II", 1, btsnoop_decode.DATALINK_H4)
        with self.assertRaises(BtsnoopError):
            list(iter_records(swapped_header))

    def test_unknown_h4_type_is_skipped_not_fatal(self):
        # ISO data (a newer H4 type not in this module's table) should not
        # break parsing of the rest of the file -- a capture is full of things
        # this tool has no use for and pklg_decode.py's philosophy
        # is to skip unknown record types rather than abort the whole trace.
        header = btsnoop_decode.BTSNOOP_MAGIC + struct.pack(">II", 1, btsnoop_decode.DATALINK_H4)
        unknown_packet = struct.pack(">IIIIQ", 2, 2, 0, 0, 0) + b"\x05\x00"
        known_packet = struct.pack(">IIIIQ", 2, 2, 0, 0, 0) + b"\x02\xAA"
        records = list(iter_records(header + unknown_packet + known_packet))
        self.assertEqual(len(records), 1)
        self.assertEqual(records[0][1], decode_att.PKT_SENT_ACL_DATA)


class EpochTests(unittest.TestCase):
    """The absolute-timestamp conversion, isolated from everything else.

    See btsnoop_decode.py's module docstring for how
    ``_BTSNOOP_TO_UNIX_EPOCH_OFFSET_US`` was derived and cross-checked. This
    only pins the round-trip through this module's own encode/decode pair,
    which is what ``encode_btsnoop``/``iter_records`` can actually promise --
    it is not a claim that the constant matches a real Android device's clock,
    which nothing here can check without one.
    """

    def test_unix_epoch_round_trips_to_zero(self):
        data = capture([(0.0, decode_att.PKT_SENT_ACL_DATA, b"\x01")])
        records = list(iter_records(data))
        self.assertAlmostEqual(records[0][0], 0.0, places=6)

    def test_raw_offset_constant_matches_its_own_encoder(self):
        # Directly exercises the constant: a record whose raw microsecond
        # field equals the offset itself must decode to unix time zero.
        header = btsnoop_decode.BTSNOOP_MAGIC + struct.pack(">II", 1, btsnoop_decode.DATALINK_H4)
        packet = b"\x02\xAA"
        record = struct.pack(
            ">IIIIQ", len(packet), len(packet), 0, 0,
            btsnoop_decode._BTSNOOP_TO_UNIX_EPOCH_OFFSET_US) + packet
        records = list(iter_records(header + record))
        self.assertAlmostEqual(records[0][0], 0.0, places=6)


class AttTests(unittest.TestCase):
    """The same scenarios as tools/test_pklg_decode.py's AttTests, run through
    the btsnoop container instead. Any divergence here is a bug in either this
    container's iter_records or in decode_att.py's assumptions about what a
    container hands it -- the whole risk the Android btsnoop pipeline's refactor exists to retire.
    """

    def _events(self, fragments):
        return list(decode_att.iter_att_events(iter_records(capture(fragments))))

    def test_write_command_carries_handle_and_value(self):
        pdu = att_pdu(0x52, 0x002B, TELEMETRY_22)
        events = self._events([(1.0, decode_att.PKT_SENT_ACL_DATA, acl(pdu))])
        self.assertEqual(len(events), 1)
        self.assertTrue(events[0].outbound)
        self.assertEqual(events[0].name, "WRITE_CMD")
        self.assertEqual(events[0].handle, 0x002B)
        self.assertEqual(events[0].value, TELEMETRY_22)

    def test_notification_is_inbound(self):
        pdu = att_pdu(0x1B, 0x002D, b"\x01\x02")
        events = self._events([(1.0, decode_att.PKT_RECV_ACL_DATA, acl(pdu))])
        self.assertFalse(events[0].outbound)
        self.assertEqual(events[0].name, "NOTIFY")

    def test_fragmented_l2cap_is_reassembled(self):
        # A 167-register curve write spans more than one HCI ACL fragment; a
        # decoder that ignores PB flags silently truncates it.
        pdu = att_pdu(0x52, 0x002B, bytes(range(256)) * 2)
        whole = acl(pdu)
        head, tail = whole[:4] + whole[4:40], whole[40:]
        head = struct.pack("<HH", CONNECTION | (0x02 << 12), len(head) - 4) + head[4:]
        continuation = struct.pack("<HH", CONNECTION | (0x01 << 12), len(tail)) + tail
        events = self._events(
            [
                (1.0, decode_att.PKT_SENT_ACL_DATA, head),
                (1.1, decode_att.PKT_SENT_ACL_DATA, continuation),
            ]
        )
        self.assertEqual(len(events), 1)
        self.assertEqual(events[0].value, bytes(range(256)) * 2)

    def test_orphan_continuation_is_dropped(self):
        tail = struct.pack("<HH", CONNECTION | (0x01 << 12), 3) + b"\x01\x02\x03"
        self.assertEqual(self._events([(1.0, decode_att.PKT_SENT_ACL_DATA, tail)]), [])


class CaptureTests(unittest.TestCase):
    def test_self_test_capture_decodes_end_to_end(self):
        frames, _handles, counts = decode_capture(btsnoop_decode._self_test_capture())
        self.assertEqual(counts["modbus"], 3)
        self.assertEqual(counts["ff55"], 1)
        self.assertEqual(counts["crc-fail"], 1)

    def test_response_is_paired_with_its_request(self):
        request = bytes.fromhex(crc16.make_command("03", 0x057C, quantity=22))
        data = capture(
            [
                (1.0, decode_att.PKT_SENT_ACL_DATA, acl(att_pdu(0x52, 0x002B, request))),
                (1.1, decode_att.PKT_RECV_ACL_DATA, acl(att_pdu(0x1B, 0x002D, TELEMETRY_22))),
            ]
        )
        frames, _handles, _counts = decode_capture(data)
        self.assertIsNotNone(frames[1].request)
        self.assertEqual(frames[1].request["address"], 0x057C)
        self.assertIn("[answers 0x057C]", frames[1].line(frames[0].timestamp))

    def test_empty_capture_reports_rather_than_crashing(self):
        frames, handles, counts = decode_capture(
            capture([(1.0, decode_att.PKT_HCI_EVENT, b"\x0E")]))
        self.assertEqual(frames, [])
        self.assertEqual(handles, {})
        self.assertEqual(counts, {})

    def test_a_capture_with_no_att_says_the_container_is_fine(self):
        # The same failure mode pklg_decode.py's RealCaptureTests guard
        # against: a capture with real, cleanly-parsed records but no GATT
        # traffic must not be reported as "the layout may be wrong".
        data = capture([(1.0, decode_att.PKT_HCI_EVENT, b"\x0E\x04\x01")])
        frames, handles, counts, records = decode_capture(data, with_records=True)
        self.assertEqual(frames, [])
        self.assertEqual(len(records), 1)
        report = decode_att.report(frames, handles, counts, False, None, records)
        self.assertIn("THE CONTAINER IS FINE", report)

    def test_no_records_at_all_says_the_layout_is_wrong(self):
        report = decode_att.report([], {}, {}, False, None, [])
        self.assertIn("container layout is wrong", report)


if __name__ == "__main__":
    unittest.main()

"""Tests for tools/verify_capture.py.

Captures are synthesised rather than recorded — we have no hardware yet, which
is the whole reason this tool exists to be ready when we do.
"""

import json
import pathlib
import struct
import unittest

from tools import verify_capture
from tools.pklg_decode import (
    PKT_NOTE, PKT_RECV_ACL_DATA, PKT_SENT_ACL_DATA, encode_pklg)

CONNECTION = 0x0040
HANDLE = 0x0012

# A real 22-register telemetry response, from tools/test_pklg_decode.py.
TELEMETRY_HEX = (
    "01032C000001130000000004D203A4005A00140169000000000168"
    "000000000000000200030000001500120140039D3978"
)


def att_write(value):
    """ATT Write Command carrying `value`."""
    return bytes([0x52]) + struct.pack("<H", HANDLE) + bytes(value)


def att_notify(value):
    """ATT Handle Value Notification carrying `value`."""
    return bytes([0x1B]) + struct.pack("<H", HANDLE) + bytes(value)


def acl(pdu):
    body = struct.pack("<HH", len(pdu), 4) + pdu
    return struct.pack("<HH", CONNECTION | (0x02 << 12), len(body)) + body


def capture(outbound_frames=(), inbound_frames=()):
    # Always at least one record: a zero-byte file is a broken container, not
    # an empty capture, and the decoder is right to reject it. A NOTE gives us
    # a valid file with no GATT traffic in it — which is the state a session
    # that captured nothing useful would actually be in.
    records = [(0.5, PKT_NOTE, b"synthetic")]
    clock = 1.0
    for frame in outbound_frames:
        records.append((clock, PKT_SENT_ACL_DATA, acl(att_write(frame))))
        clock += 0.1
    for frame in inbound_frames:
        records.append((clock, PKT_RECV_ACL_DATA, acl(att_notify(frame))))
        clock += 0.1
    return encode_pklg(records)


def telemetry_block(overrides=None):
    """A telemetry response with individual registers overridden."""
    raw = bytearray.fromhex(TELEMETRY_HEX)
    for index, value in (overrides or {}).items():
        offset = 3 + 2 * index
        raw[offset : offset + 2] = value.to_bytes(2, "big")
    return bytes(raw)


def frames_of(data):
    frames, _handles, _counts = verify_capture.pklg_decode.decode_capture(data)
    return frames


class CommandVerification(unittest.TestCase):

    def setUp(self):
        self.commands = json.loads(
            pathlib.Path("tests/vectors/commands.json").read_text())
        self.shot_start = next(c for c in self.commands if c["name"] == "shot_start")

    def test_a_predicted_frame_seen_on_the_wire_is_confirmed(self):
        # The strongest thing a passive capture can give: our predicted bytes,
        # byte for byte, actually sent.
        data = capture(outbound_frames=[bytes.fromhex(self.shot_start["hex"])])

        results = verify_capture.verify_commands(frames_of(data))

        verdict = next(r for r in results if r["claim"] == "shot_start")
        self.assertEqual(verdict["verdict"], "CONFIRMED")

    def test_a_command_that_never_appears_is_unseen_not_contradicted(self):
        # A capture that did not exercise a command says nothing about it. That
        # is a gap in the session, not evidence against the map.
        results = verify_capture.verify_commands(frames_of(capture()))

        self.assertTrue(results)
        self.assertTrue(all(r["verdict"] == "UNSEEN" for r in results))

    def test_actuating_commands_are_flagged(self):
        results = verify_capture.verify_commands(frames_of(capture()))
        actuating = [r for r in results if r["actuating"]]

        self.assertTrue(actuating, "the corpus has actuating commands to flag")


class TelemetryVerification(unittest.TestCase):

    def test_a_register_that_moves_is_observed_not_confirmed(self):
        # Watching a number change and deciding what it means are different
        # acts. This script only did the first, and the verdict says so.
        data = capture(inbound_frames=[
            telemetry_block({5: 930}),
            telemetry_block({5: 934}),
        ])

        results, blocks = verify_capture.verify_telemetry(frames_of(data))

        self.assertEqual(blocks, 2)
        moved = [r for r in results if r["verdict"] == "OBSERVED"]
        self.assertTrue(moved)
        self.assertNotIn("CONFIRMED", {r["verdict"] for r in results})

    def test_a_live_register_the_app_never_reads_is_a_contradiction(self):
        # The telemetry-semantics work case, and the single most valuable thing a passive
        # capture can turn up. Register 0 is marked `app_reads: false`; static
        # analysis is structurally incapable of noticing it carrying data.
        data = capture(inbound_frames=[
            telemetry_block({0: 11}),
            telemetry_block({0: 77}),
        ])

        results, _ = verify_capture.verify_telemetry(frames_of(data))

        reg0 = next(r for r in results if r["claim"].startswith("reg 0 "))
        self.assertEqual(reg0["verdict"], "CONTRADICTED")
        self.assertIn("app ignores", reg0["detail"])

    def test_an_unread_register_that_stays_flat_is_not_a_contradiction(self):
        # Absence of movement is not evidence of anything — the capture simply
        # did not provoke it.
        data = capture(inbound_frames=[telemetry_block(), telemetry_block()])

        results, _ = verify_capture.verify_telemetry(frames_of(data))

        reg0 = next(r for r in results if r["claim"].startswith("reg 0 "))
        self.assertEqual(reg0["verdict"], "UNSEEN")

    def test_a_flat_known_field_is_unseen_not_contradicted(self):
        # Plenty of real fields are constant on an idle machine. Calling that a
        # contradiction would cry wolf on every passive capture.
        data = capture(inbound_frames=[telemetry_block(), telemetry_block()])

        results, _ = verify_capture.verify_telemetry(frames_of(data))

        flat = [r for r in results if r["verdict"] == "UNSEEN"]
        self.assertTrue(flat)
        self.assertNotIn("CONTRADICTED", {r["verdict"] for r in results})

    def test_a_capture_with_no_telemetry_yields_nothing_rather_than_crashing(self):
        results, blocks = verify_capture.verify_telemetry(frames_of(capture()))

        self.assertEqual(blocks, 0)
        self.assertEqual(results, [])

    def test_non_telemetry_inbound_frames_are_ignored(self):
        # A Bookoo weight frame is not a Modbus telemetry block and must not be
        # parsed as one.
        data = capture(inbound_frames=[bytes.fromhex("030B0102030405060708")])

        results, blocks = verify_capture.verify_telemetry(frames_of(data))

        self.assertEqual(blocks, 0)
        self.assertEqual(results, [])


if __name__ == "__main__":
    unittest.main()

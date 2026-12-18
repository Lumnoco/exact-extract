#!/usr/bin/env python3
"""Tests for tools/decode_settings.py and tests/vectors/settings-0183.json.

Run from the repo root::

    python3 -m unittest discover -s tools -p 'test_*.py' -t .

NOTE ON SCOPE: the 0x0183 per-field offset map is *unresolved* (see
A research note that is not in the public release). These tests therefore lock down the
things that ARE established — the framing, the CRC-valid request frames that
prove the address is real, and the data-driven transform mechanics — plus the
two offsets (+9, +14) placed with 'likely' confidence. They deliberately do NOT
assert real-machine field values, because there is no capture yet.
"""

import contextlib
import io
import json
import os
import sys
import unittest

# Without this the module imports only when some *other* test file has already
# put `tools/` on the path — so running this file on its own failed while the
# full discover passed. A test you cannot run in isolation is one you stop
# running while you are debugging it.
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))

import decode_settings  # noqa: E402
from decode_settings import (
    DecodeError,
    build_read_request,
    crc16_modbus,
    decode_frame,
    decode_registers,
    load_map,
    parse_frame,
)

_HERE = os.path.dirname(os.path.abspath(__file__))
_MAP_PATH = os.path.join(_HERE, os.pardir, "tests", "vectors", "settings-0183.json")


def make_response(registers):
    """Build a CRC-valid FC03 response frame carrying ``registers`` (u16 each)."""
    body = bytes([0x01, 0x03, len(registers) * 2])
    for reg in registers:
        body += bytes([(reg >> 8) & 0xFF, reg & 0xFF])
    crc = crc16_modbus(body)
    return (body + bytes([crc & 0xFF, (crc >> 8) & 0xFF])).hex().upper()


class Crc16Tests(unittest.TestCase):
    def test_known_vector(self):
        # Classic CRC-16/MODBUS check value for b"123456789".
        self.assertEqual(crc16_modbus(b"123456789"), 0x4B37)

    def test_empty(self):
        self.assertEqual(crc16_modbus(b""), 0xFFFF)


class AddressIsRealTests(unittest.TestCase):
    """The core the settings-block decode finding: 0x0183 is a genuine Modbus register."""

    def test_qty16_request_frame_is_crc_valid_and_targets_0x0183(self):
        frame = build_read_request(0x0183, 16)
        self.assertEqual(frame, "010301830010B412")
        raw = bytes.fromhex(frame)
        self.assertEqual((raw[2] << 8) | raw[3], 0x0183)  # start register
        self.assertEqual((raw[4] << 8) | raw[5], 16)      # quantity
        self.assertEqual(crc16_modbus(raw[:-2]), raw[-2] | (raw[-1] << 8))

    def test_qty64_request_frame_matches_constant_pool_string(self):
        # pp.txt:11184  String: "010301830040B42E"
        self.assertEqual(build_read_request(0x0183, 64), "010301830040B42E")

    def test_sibling_0x0000_request_frame(self):
        # pp.txt:11175  String: "0103000000258411"  (getDeviceSetting, qty 37)
        self.assertEqual(build_read_request(0x0000, 37), "0103000000258411")

    def test_387_decimal_equals_0x0183(self):
        self.assertEqual(387, 0x0183)
        self.assertEqual(build_read_request(387, 64), build_read_request(0x0183, 64))

    def test_build_request_rejects_out_of_range(self):
        with self.assertRaises(DecodeError):
            build_read_request(0x1FFFF, 16)
        with self.assertRaises(DecodeError):
            build_read_request(0x0183, 0)
        with self.assertRaises(DecodeError):
            build_read_request(0x0183, 200)


class ParseFrameTests(unittest.TestCase):
    def test_parse_qty16(self):
        regs = list(range(16))
        self.assertEqual(parse_frame(make_response(regs)), regs)

    def test_parse_qty64(self):
        regs = [(i * 7) & 0xFFFF for i in range(64)]
        self.assertEqual(parse_frame(make_response(regs)), regs)

    def test_accepts_bytes_input(self):
        regs = [0] * 16
        self.assertEqual(parse_frame(bytes.fromhex(make_response(regs))), regs)

    def test_big_endian_registers(self):
        self.assertEqual(parse_frame(make_response([0x1234, 0xABCD] + [0] * 14))[:2],
                         [0x1234, 0xABCD])

    def test_reject_odd_hex(self):
        with self.assertRaises(DecodeError):
            parse_frame("0103200")

    def test_reject_wrong_slave(self):
        frame = bytearray(bytes.fromhex(make_response([0] * 16)))
        frame[0] = 0x02
        with self.assertRaises(DecodeError):
            parse_frame(bytes(frame))

    def test_reject_wrong_function(self):
        frame = bytearray(bytes.fromhex(make_response([0] * 16)))
        frame[1] = 0x04
        with self.assertRaises(DecodeError):
            parse_frame(bytes(frame))

    def test_reject_odd_byte_count(self):
        # 01 03 1F <31 bytes> CRC  -> byte count not a whole number of registers
        body = bytes([0x01, 0x03, 0x1F]) + b"\x00" * 0x1F
        crc = crc16_modbus(body)
        frame = (body + bytes([crc & 0xFF, crc >> 8])).hex()
        with self.assertRaises(DecodeError):
            parse_frame(frame)

    def test_reject_length_mismatch(self):
        frame = make_response([0] * 16)[:-2] + "DEADBEEF"
        with self.assertRaises(DecodeError):
            parse_frame(frame)

    def test_reject_non_settings_quantity(self):
        # qty 20 is a 0x057C telemetry shape, not a settings block.
        with self.assertRaises(DecodeError):
            parse_frame(make_response([0] * 20))

    def test_reject_too_short(self):
        with self.assertRaises(DecodeError):
            parse_frame("0103")


class DecodeRegistersTests(unittest.TestCase):
    def test_water_box_alert_transform(self):
        regs = [0] * 64
        regs[9] = 2
        self.assertIs(decode_registers(regs, block="0x0183")["setWaterBoxAlert"], True)
        regs[9] = 0
        self.assertIs(decode_registers(regs, block="0x0183")["setWaterBoxAlert"], False)

    def test_raw_transform_hotwaterml(self):
        regs = [0] * 64
        regs[14] = 275
        self.assertEqual(decode_registers(regs, block="0x0183")["hotWaterMl"], 275)

    def test_div_transform_offset18(self):
        regs = [0] * 64
        regs[18] = 935
        got = decode_registers(regs, block="0x0183", include_unnamed=True)
        self.assertEqual(got["offset_18"], 93.5)

    def test_unnamed_hidden_by_default(self):
        regs = [0] * 64
        self.assertNotIn("offset_18", decode_registers(regs, block="0x0183"))
        self.assertIn("offset_18", decode_registers(regs, block="0x0183", include_unnamed=True))

    def test_out_of_range_index_skipped(self):
        # qty-16 read: offset 18 is absent, must not raise or appear.
        regs = [0] * 16
        got = decode_registers(regs, block="0x0183", include_unnamed=True)
        self.assertNotIn("offset_18", got)
        self.assertIn("setWaterBoxAlert", got)  # offset 9 is in range

    def test_min_confidence_filter(self):
        regs = [0] * 64
        high = decode_registers(regs, block="0x0183", min_confidence="likely",
                                include_unnamed=True)
        self.assertIn("setWaterBoxAlert", high)   # 'likely'
        self.assertNotIn("offset_18", high)       # 'guess'

    def test_sibling_block_transforms(self):
        regs = [0] * 37
        regs[6] = 0    # switchSteamSet eq:0 -> True
        regs[7] = 5    # switchHotSet   eq:0 -> False
        regs[8] = 118  # steamTemperature raw
        regs[36] = 2   # enableSavePower eq:2 -> True
        got = decode_registers(regs, block="0x0000")
        self.assertIs(got["switchSteamSet"], True)
        self.assertIs(got["switchHotSet"], False)
        self.assertEqual(got["steamTemperature"], 118)
        self.assertIs(got["enableSavePower"], True)

    def test_unknown_block_raises(self):
        with self.assertRaises(DecodeError):
            decode_registers([0] * 16, block="0x9999")


class RoundTripTests(unittest.TestCase):
    def test_registers_survive_frame_round_trip(self):
        for qty in (16, 64):
            regs = [((i * 137) + 3) & 0xFFFF for i in range(qty)]
            self.assertEqual(parse_frame(make_response(regs)), regs)

    def test_decode_frame_matches_decode_registers(self):
        regs = [0] * 64
        regs[9], regs[14], regs[18] = 2, 250, 935
        via_frame = decode_frame(make_response(regs), block="0x0183", include_unnamed=True)
        via_regs = decode_registers(regs, block="0x0183", include_unnamed=True)
        self.assertEqual(via_frame, via_regs)


class VectorFileTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        with open(_MAP_PATH, encoding="utf-8") as handle:
            cls.doc = json.load(handle)

    def test_status_is_unresolved(self):
        self.assertEqual(self.doc["status"], "unresolved")

    def test_address_verdict_recorded(self):
        verdict = self.doc["block"]["address_verdict"]
        self.assertTrue(verdict["real"])
        self.assertEqual(verdict["confidence"], "confirmed")
        self.assertFalse(verdict["smi_doubling_applies"])

    def test_request_frame_vectors(self):
        for vec in self.doc["vectors"]:
            if vec["kind"] != "request_frame":
                continue
            with self.subTest(vec=vec["name"]):
                got = build_read_request(vec["input"]["register"], vec["input"]["quantity"])
                self.assertEqual(got, vec["expected"])

    def test_request_frame_construction_examples(self):
        for ex in self.doc["request_frame_construction"]["examples"]:
            with self.subTest(ex=ex["frame"]):
                self.assertEqual(build_read_request(ex["register"], ex["quantity"]), ex["frame"])
                # CRC of the documented body must match the documented frame.
                self.assertEqual(
                    crc16_modbus(bytes.fromhex(ex["body"])),
                    int(ex["frame"][-4:-2], 16) | (int(ex["frame"][-2:], 16) << 8),
                )

    def test_response_vectors(self):
        for vec in self.doc["vectors"]:
            if vec["kind"] not in ("response", "response_registers"):
                continue
            with self.subTest(vec=vec["name"]):
                if vec["kind"] == "response":
                    regs = parse_frame(vec["frame"])
                    if "expected_registers" in vec:
                        self.assertEqual(regs, vec["expected_registers"])
                    if "expected_registers_nonzero" in vec:
                        for idx, val in vec["expected_registers_nonzero"].items():
                            self.assertEqual(regs[int(idx)], val)
                else:
                    regs = [0] * vec["quantity"]
                    for idx, val in vec.get("registers_nonzero", {}).items():
                        regs[int(idx)] = val
                for block_key in ("0x0183", "0x0000"):
                    expected = vec.get("expected_fields_%s" % block_key)
                    if not expected:
                        continue
                    got = decode_registers(regs, block=block_key, include_unnamed=True)
                    for fname, fval in expected.items():
                        self.assertEqual(got.get(fname), fval, msg="%s / %s" % (vec["name"], fname))

    def test_reject_vectors(self):
        for vec in self.doc["vectors"]:
            if vec["kind"] != "reject":
                continue
            with self.subTest(vec=vec["name"]):
                with self.assertRaises(DecodeError):
                    parse_frame(vec["frame"])

    def test_every_offset_entry_has_evidence_and_confidence(self):
        for key in ("offsets_0x0183", "sibling_offsets_0x0000"):
            for entry in self.doc[key]:
                with self.subTest(entry="%s/%s" % (key, entry.get("field"))):
                    self.assertIn(entry["confidence"], ("confirmed", "likely", "guess"))
                    self.assertTrue(entry.get("evidence"))
                    self.assertIn(entry.get("transform", "raw").split(":")[0],
                                  ("raw", "eq", "ne", "div", "div_floor"))

    def test_run_vectors_entrypoint_passes(self):
        with contextlib.redirect_stdout(io.StringIO()):
            rc = decode_settings._run_vectors(load_map())
        self.assertEqual(rc, 0)


class AsFoundBaselineTests(unittest.TestCase):
    """The one vector in this file that came off a machine."""

    def setUp(self):
        self.doc = load_map()
        self.baseline = decode_settings.baseline_registers(self.doc)

    def test_baseline_is_a_full_64_register_read(self):
        self.assertEqual(len(self.baseline), 64)

    def test_baseline_is_marked_as_hardware(self):
        vector = next(
            v for v in self.doc["vectors"] if v["name"] == "as_found_baseline_run09")
        self.assertEqual(vector["evidence_source"], "hardware")

    def test_baseline_matches_the_registers_the_machine_returned(self):
        """Pinned to the wire frame, not to a hand transcription of it.

        The first transcription dropped offset 17 (water probe, 1), so a diff
        against the baseline reported a change nobody made.
        """
        expected = {8: 21, 9: 1, 10: 135, 11: 30000, 12: 1, 13: 150, 14: 50,
                    17: 1, 55: 28000, 56: 800}
        actual = {i: v for i, v in enumerate(self.baseline) if v}
        self.assertEqual(actual, expected)
        vector = next(
            v for v in self.doc["vectors"] if v["name"] == "as_found_baseline_run09")
        crc_ok = lambda raw: crc16_modbus(raw[:-2]) == int.from_bytes(raw[-2:], "little")
        self.assertEqual(
            parse_frame(vector["response_frame"], self.doc, verify_crc=crc_ok),
            self.baseline)

    def test_hot_water_reads_as_a_plausible_dose(self):
        """Weak corroboration for offset 14, which was static-analysis only.

        50 mL is a sane hot-water dose. It does not *prove* the placement, but a
        placement that produced 30000 there would have falsified it.
        """
        fields = decode_settings.decode_registers(self.baseline, block="0x0183")
        self.assertEqual(fields["hotWaterMl"], 50)

    def test_water_box_alert_is_on_because_the_firmware_tests_non_zero(self):
        """The contradiction a hardware capture raised, resolved by the firmware.

        The map used to model offset 9 as `eq:2` — "raw value 2 means enabled" —
        which admits only 0 and 2 while a production Lita holds **1**, and so
        reported their enabled alert as `False`.

        the firmware settles it: it gates the water-fill-timeout warning
        (code 1) on `state + 0x318 == 0`, which is settings offset 9, testing
        zero against non-zero. Zero is off, anything else is on.
        """
        self.assertEqual(self.baseline[9], 1)
        entry = next(e for e in self.doc["offsets_0x0183"] if e["offset"] == 9)
        self.assertEqual(entry["transform"], "ne:0")
        self.assertTrue(entry["polarity_verified"])
        self.assertEqual(entry["confidence"], "confirmed")
        fields = decode_settings.decode_registers(self.baseline, block="0x0183")
        self.assertIs(fields["setWaterBoxAlert"], True,
                      "the machine's water-box alert is ON; eq:2 called it False")

    def test_ne_transform_is_zero_off_anything_else_on(self):
        regs = [0] * 64
        for raw, expected in ((0, False), (1, True), (2, True), (255, True)):
            regs[9] = raw
            with self.subTest(raw=raw):
                self.assertIs(
                    decode_settings.decode_registers(regs, block="0x0183")["setWaterBoxAlert"],
                    expected)


class DiffTests(unittest.TestCase):
    """`--diff` is the method for mapping this block, so it gets real tests."""

    def setUp(self):
        self.doc = load_map()
        self.baseline = decode_settings.baseline_registers(self.doc)

    def test_no_change_produces_no_rows(self):
        self.assertEqual(
            decode_settings.diff_registers(self.baseline, self.baseline, self.doc), [])

    def test_a_moved_offset_is_reported_with_its_absolute_register(self):
        after = list(self.baseline)
        after[14] = 120
        changes = decode_settings.diff_registers(self.baseline, after, self.doc)
        self.assertEqual(len(changes), 1)
        self.assertEqual(changes[0]["offset"], 14)
        self.assertEqual(changes[0]["abs_register"], 401)   # 387 + 14
        self.assertEqual(changes[0]["before"], 50)
        self.assertEqual(changes[0]["after"], 120)
        self.assertEqual(changes[0]["delta"], 70)
        self.assertEqual(changes[0]["field"], "hotWaterMl")

    def test_a_change_on_unplaced_ground_is_reported_just_as_loudly(self):
        """The interesting case. An unnamed hit is the whole point of diffing."""
        after = list(self.baseline)
        after[30] = 7
        changes = decode_settings.diff_registers(self.baseline, after, self.doc)
        self.assertEqual(len(changes), 1)
        self.assertEqual(changes[0]["offset"], 30)
        self.assertIsNone(changes[0]["field"])

    def test_several_offsets_move_together(self):
        after = list(self.baseline)
        after[11] = 25000
        after[30] = 7
        changes = decode_settings.diff_registers(self.baseline, after, self.doc)
        self.assertEqual([c["offset"] for c in changes], [11, 30])
        self.assertEqual(changes[0]["delta"], -5000)

    def test_a_value_going_to_zero_is_a_change(self):
        """Not a falsy-check: an offset clearing to 0 is exactly as informative."""
        after = list(self.baseline)
        after[8] = 0
        changes = decode_settings.diff_registers(self.baseline, after, self.doc)
        self.assertEqual([c["offset"] for c in changes], [8])
        self.assertEqual(changes[0]["after"], 0)

    def test_diff_against_the_sibling_block_uses_absolute_registers(self):
        before = [0] * 37
        after = [0] * 37
        after[5] = 2
        changes = decode_settings.diff_registers(before, after, self.doc, block="0x0000")
        self.assertEqual(changes[0]["abs_register"], 5, "the 0x0000 block starts at 0")

    def test_cli_diff_round_trips_through_the_baseline_keyword(self):
        after = list(self.baseline)
        after[14] = 120
        argv = ["--diff", "baseline", " ".join(str(v) for v in after)]
        buffer = io.StringIO()
        with contextlib.redirect_stdout(buffer):
            rc = decode_settings._main(argv)
        self.assertEqual(rc, 0)
        self.assertIn("hotWaterMl", buffer.getvalue())
        self.assertIn("401", buffer.getvalue())


if __name__ == "__main__":
    unittest.main()

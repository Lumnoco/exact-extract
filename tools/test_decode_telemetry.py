#!/usr/bin/env python3
"""Tests for the 0x057C telemetry reference decoder.

Run from the worktree root::

    python3 -m unittest discover -s tools -p 'test_*.py' -t .

CRC bytes in these fixtures are hardcoded on purpose -- CRC-16/MODBUS lives in
``tools/crc16.py``, which is owned elsewhere.
"""

import os
import sys
import unittest

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))

from decode_telemetry import (  # noqa: E402
    DecodeError,
    decode_frame,
    decode_registers,
    load_map,
    parse_frame,
)

# Hardcoded, CRC-correct fixtures (same frames as the JSON vectors).
FRAME_22 = (
    "01032C000001130000000004D203A4005A00140169000000000168"
    "000000000000000200030000001500120140039D3978"
)
FRAME_20 = (
    "010328000001130000000004D203A4005A00140169000000000168"
    "0000000000000002000300000015 0012 3027".replace(" ", "")
)

ALL_FLAGS_ON = {
    "is_fast_time": True,
    "is_fast_speed": True,
    "has_scale": True,
    "is_clean": False,
}


class MapIntegrityTest(unittest.TestCase):
    """The map is the contract a Swift decoder is written against."""

    def setUp(self):
        self.map = load_map()

    def test_block_identifies_057c(self):
        self.assertEqual(self.map["block"]["start_register"], 0x057C)
        self.assertEqual(self.map["block"]["function_code"], 3)
        self.assertEqual(self.map["block"]["quantities"], [20, 22])

    def test_register_offsets_follow_the_stated_convention(self):
        for entry in self.map["registers"]:
            index = entry["index"]
            self.assertEqual(entry["data_byte_offset"], 2 * index, "register %d" % index)
            self.assertEqual(entry["frame_byte_offset"], 3 + 2 * index, "register %d" % index)

    def test_register_indices_are_dense_and_ordered(self):
        indices = [entry["index"] for entry in self.map["registers"]]
        self.assertEqual(indices, list(range(22)))

    def test_every_field_confidence_is_labelled(self):
        allowed = {"confirmed", "likely", "guess"}
        for field in self.map["fields"]:
            self.assertIn(field["confidence"], allowed, field["name"])

    def test_fields_only_cite_registers_that_exist(self):
        by_index = {entry["index"]: entry for entry in self.map["registers"]}
        for field in self.map["fields"]:
            entry = by_index[field["source_register"]]
            self.assertEqual(entry["role"], "field", field["name"])
            self.assertIn(field["name"], entry["field"].split(","))


class VectorTest(unittest.TestCase):
    """Every bundled vector must decode to its recorded expectation."""

    def setUp(self):
        self.map = load_map()

    def test_all_vectors_decode_as_expected(self):
        self.assertTrue(self.map["vectors"], "no vectors in the map")
        for vector in self.map["vectors"]:
            with self.subTest(vector=vector["name"]):
                decoded = decode_frame(vector["frame"], flags=vector["flags"])
                self.assertEqual(set(decoded), set(vector["expected"]))
                for name, expected in vector["expected"].items():
                    self.assertAlmostEqual(decoded[name], expected, places=6, msg=name)

    def test_vector_frames_match_their_recorded_registers(self):
        for vector in self.map["vectors"]:
            with self.subTest(vector=vector["name"]):
                self.assertEqual(parse_frame(vector["frame"]), vector["raw_registers"])


class BlockLengthTest(unittest.TestCase):
    """Both the 20- and the 22-register block lengths must work."""

    def test_22_register_block(self):
        registers = parse_frame(FRAME_22)
        self.assertEqual(len(registers), 22)
        decoded = decode_frame(FRAME_22, flags=ALL_FLAGS_ON)
        self.assertAlmostEqual(decoded["waterLevel"], 320.0)
        self.assertAlmostEqual(decoded["temperatureWater"], 92.5)

    def test_20_register_block(self):
        registers = parse_frame(FRAME_20)
        self.assertEqual(len(registers), 20)
        decoded = decode_frame(FRAME_20, flags=ALL_FLAGS_ON)
        # Registers 20/21 are absent; the app substitutes 0 and so do we.
        self.assertAlmostEqual(decoded["waterLevel"], 0.0)
        self.assertAlmostEqual(decoded["temperatureWater"], 0.0)

    def test_shared_registers_decode_identically_across_lengths(self):
        wide = decode_frame(FRAME_22, flags=ALL_FLAGS_ON)
        narrow = decode_frame(FRAME_20, flags=ALL_FLAGS_ON)
        for name in ("temperatureBrew", "temperatureSteam", "pbar", "tbar", "tweight", "tflow"):
            self.assertAlmostEqual(wide[name], narrow[name], msg=name)

    def test_accepts_bytes_as_well_as_hex(self):
        self.assertEqual(parse_frame(bytes.fromhex(FRAME_22)), parse_frame(FRAME_22))


class ScalingTest(unittest.TestCase):
    """Spot-check each scaling rule against a synthetic register list."""

    def _registers(self, **overrides):
        registers = [0] * 22
        for index, value in overrides.items():
            registers[int(index[1:])] = value
        return registers

    def test_temperatures_are_tenths_of_a_degree(self):
        decoded = decode_registers(self._registers(r4=1234, r5=932))
        self.assertAlmostEqual(decoded["temperatureSteam"], 123.4)
        self.assertAlmostEqual(decoded["temperatureBrew"], 93.2)

    def test_pressure_is_tenths_of_a_bar_and_tbar_clamps_at_12(self):
        decoded = decode_registers(self._registers(r6=90))
        self.assertAlmostEqual(decoded["pbar"], 9.0)
        self.assertAlmostEqual(decoded["tbar"], 9.0)
        clamped = decode_registers(self._registers(r6=200))
        self.assertAlmostEqual(clamped["pbar"], 20.0, msg="pbar is not clamped")
        self.assertAlmostEqual(clamped["tbar"], 12.0, msg="tbar clamps at 12")

    def test_pumped_volume_is_unscaled(self):
        # Register 7 is a millilitre counter, not a rate: the only flow-ish
        # field the app does not divide by 10.
        self.assertAlmostEqual(
            decode_registers(self._registers(r7=37))["pumpedVolumeMl"], 37.0)

    def test_pump_active_time_is_unscaled(self):
        # Register 13 is whole seconds and is NOT governed by is_fast_time —
        # that flag applies to register 1 only. The vendor app never reads this
        # register at all, so there is no app behaviour to mirror here.
        for fast in (True, False):
            with self.subTest(is_fast_time=fast):
                decoded = decode_registers(
                    self._registers(r13=21), flags={"is_fast_time": fast})
                self.assertAlmostEqual(decoded["pumpActiveTime"], 21.0)

    def test_pump_time_and_wall_clock_are_separate_fields(self):
        # The dwell case. Register 1 counts wall-clock deciseconds since brew
        # start, register 13 counts pump-on seconds; on a profile with waits
        # they diverge, and the gap is the dwell. Reading either as "shot time"
        # loses that.
        decoded = decode_registers(self._registers(r1=275, r13=21))
        self.assertAlmostEqual(decoded["tTime"], 27.5)
        self.assertAlmostEqual(decoded["pumpActiveTime"], 21.0)

    def test_scale_weight_floors_to_whole_grams(self):
        decoded = decode_registers(self._registers(r8=369))
        self.assertEqual(decoded["scaleWeightG"], 36)
        self.assertIsInstance(decoded["scaleWeightG"], int)

    def test_time_scaling_follows_is_fast_time(self):
        fast = decode_registers(self._registers(r1=275), flags={"is_fast_time": True})
        slow = decode_registers(self._registers(r1=275), flags={"is_fast_time": False})
        self.assertAlmostEqual(fast["tTime"], 27.5)
        self.assertAlmostEqual(slow["tTime"], 275.0)

    def test_time_is_omitted_when_not_positive(self):
        self.assertNotIn("tTime", decode_registers(self._registers(r1=0)))

    def test_flow_scaling_follows_is_fast_speed(self):
        fast = decode_registers(self._registers(r18=21), flags={"is_fast_speed": True})
        slow = decode_registers(self._registers(r18=21), flags={"is_fast_speed": False})
        self.assertAlmostEqual(fast["tflow"], 2.1)
        self.assertAlmostEqual(slow["tflow"], 12.0, msg="unscaled flow clamps at 12")

    def test_scale_flow_divide_is_unconditional(self):
        for is_fast_speed in (True, False):
            decoded = decode_registers(
                self._registers(r19=18), flags={"is_fast_speed": is_fast_speed}
            )
            self.assertAlmostEqual(decoded["scaleFlow"], 1.8)

    def test_weight_and_scale_flow_zero_without_a_scale(self):
        decoded = decode_registers(self._registers(r11=360, r19=18), flags={"has_scale": False})
        self.assertAlmostEqual(decoded["tweight"], 0.0)
        self.assertAlmostEqual(decoded["scaleFlow"], 0.0)

    def test_cleaning_omits_scale_flow_but_keeps_flow(self):
        # `is_fast_speed` is stated rather than defaulted. This test is about
        # what a CLEAN does to scaleFlow, and it silently rode on the default
        # being True until a hardware capture measured it False on hardware — at
        # which point a test that had nothing to do with speed scaling failed.
        # A test should pin the flags it depends on and let the default move.
        decoded = decode_registers(
            self._registers(r18=21, r19=18),
            flags={"is_clean": True, "is_fast_speed": True},
        )
        self.assertNotIn("scaleFlow", decoded)
        self.assertAlmostEqual(decoded["tflow"], 2.1)

    def test_warn_number_is_raw(self):
        decoded = decode_registers(self._registers(r2=6))
        self.assertEqual(decoded["warnNum"], 6)
        self.assertIsInstance(decoded["warnNum"], int)


class RejectionTest(unittest.TestCase):
    """Malformed input must raise, never silently mis-decode."""

    def test_rejects_odd_length_hex(self):
        with self.assertRaises(DecodeError):
            parse_frame("01032C0")

    def test_rejects_non_hex(self):
        with self.assertRaises(DecodeError):
            parse_frame("01032Cnothex")

    def test_rejects_empty_and_stub_frames(self):
        for frame in ("", "01", "0103", "010328"):
            with self.subTest(frame=frame):
                with self.assertRaises(DecodeError):
                    parse_frame(frame)

    def test_rejects_truncated_frame(self):
        with self.assertRaises(DecodeError):
            parse_frame(FRAME_20[:-8])

    def test_rejects_overlong_frame(self):
        with self.assertRaises(DecodeError):
            parse_frame(FRAME_20 + "00")

    def test_rejects_wrong_function_code(self):
        with self.assertRaises(DecodeError):
            parse_frame("0104" + FRAME_20[4:])

    def test_rejects_wrong_slave_address(self):
        with self.assertRaises(DecodeError):
            parse_frame("02" + FRAME_20[2:])

    def test_rejects_odd_byte_count(self):
        with self.assertRaises(DecodeError):
            parse_frame("010303" + "00" * 3 + "0000")

    def test_rejects_a_block_of_the_wrong_quantity(self):
        # A well-formed FC03 response for 4 registers -- valid Modbus, wrong block.
        with self.assertRaises(DecodeError) as ctx:
            parse_frame("010308" + "00" * 8 + "0000")
        self.assertIn("not a 0x057C telemetry block", str(ctx.exception))

    def test_rejects_wrong_python_type(self):
        with self.assertRaises(DecodeError):
            parse_frame(12345)

    def test_crc_hook_can_reject(self):
        with self.assertRaises(DecodeError) as ctx:
            parse_frame(FRAME_20, verify_crc=lambda _raw: False)
        self.assertIn("CRC", str(ctx.exception))

    def test_crc_hook_passes_the_whole_frame(self):
        seen = []

        def spy(raw):
            seen.append(raw)
            return True

        parse_frame(FRAME_20, verify_crc=spy)
        self.assertEqual(seen[0], bytes.fromhex(FRAME_20))


if __name__ == "__main__":
    unittest.main()

#!/usr/bin/env python3
"""Tests for tools/curve_codec.py.

Run from the worktree root::

    python3 -m unittest discover -s tools -p 'test_*.py' -t .
"""

import os
import sys
import unittest

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))

import crc16  # noqa: E402
import curve_codec  # noqa: E402
from curve_codec import CurveEncodingError, EmptySlotError  # noqa: E402


LAYOUT = curve_codec.load_layout()

READ_BACK = LAYOUT["read_back"]["examples"][0]


def example(name_fragment):
    for ex in LAYOUT["examples"]:
        if name_fragment in ex["name"]:
            return ex
    raise AssertionError("no example matching %r" % name_fragment)


class WorkedExampleTests(unittest.TestCase):
    def test_two_stage_constant_pressure_matches_vector(self):
        ex = example("two-stage constant-pressure")
        self.assertEqual(curve_codec.encode(ex["curve"], LAYOUT), ex["ops"])

    def test_flow_priority_stage_matches_vector(self):
        ex = example("single flow-priority stage")
        self.assertEqual(curve_codec.encode(ex["curve"], LAYOUT), ex["ops"])

    def test_mode_2_matches_vector(self):
        ex = example("mode 2 variable pressure")
        self.assertEqual(curve_codec.encode(ex["curve"], LAYOUT), ex["ops"])

    def test_stage_addresses_use_stride_nine(self):
        ex = example("two-stage constant-pressure")
        ops = curve_codec.encode(ex["curve"], LAYOUT)
        stage_ops = [o for o in ops
                     if o["fc"] == "10" and 2048 < o["address"] < 2048 + 167]
        self.assertEqual([o["address"] for o in stage_ops], [2056, 2065])

    def test_bar_is_scaled_by_ten(self):
        ex = example("two-stage constant-pressure")
        ops = curve_codec.encode(ex["curve"], LAYOUT)
        self.assertEqual(ops[1]["registers"][1], 30)   # bar 3.0 -> 30
        self.assertEqual(ops[2]["registers"][1], 90)   # bar 9.0 -> 90

    def test_last_stage_end_marker_is_one_not_two(self):
        """Our analysis tooling shows a raw `2`; that is the doubled form of 1."""
        ex = example("two-stage constant-pressure")
        ops = curve_codec.encode(ex["curve"], LAYOUT)
        self.assertEqual(ops[1]["registers"][4], 0)
        self.assertEqual(ops[2]["registers"][4], 1)

    def test_slot_recipe_ends_with_single_fc06_at_87_plus_k(self):
        ex = example("single flow-priority stage")   # keyNum 3
        ops = curve_codec.encode(ex["curve"], LAYOUT)
        # real_mode 2 since the weight-vs-volume target study: the value the vendor app sends.
        self.assertEqual(ops[-1], {"fc": "06", "address": 89, "value": 2})
        self.assertEqual(sum(1 for o in ops if o["fc"] == "06"), 1)


class SmiTrapRegressionTests(unittest.TestCase):
    """Guards against re-introducing the smi-doubled constants from our analysis tooling."""

    def test_slot_capacity_is_167_not_334(self):
        self.assertEqual(LAYOUT["slots"]["capacity_registers"], 167)

    def test_slot_bases_are_the_undoubled_values(self):
        self.assertEqual(
            LAYOUT["slots"]["base_by_key_num"],
            {"1": 2048, "2": 2560, "3": 3048, "4": 3560},
        )

    def test_free_slot_is_760_by_64(self):
        self.assertEqual(LAYOUT["free_slot"]["base"], 760)
        self.assertEqual(LAYOUT["free_slot"]["num"], 64)

    def test_no_op_ever_carries_167_or_334_registers(self):
        for ex in LAYOUT["examples"]:
            for op in curve_codec.encode(ex["curve"], LAYOUT):
                if op["fc"] == "10":
                    self.assertNotIn(len(op["registers"]), (167, 334))


class SlotGeometryTests(unittest.TestCase):
    def test_eighteen_stages_fit_the_167_register_slot_exactly(self):
        """8 + 9*17 + 6 == 167 — the exact fit corroborates header/stride/width."""
        self.assertEqual(curve_codec.max_stages(LAYOUT), 18)
        spec = LAYOUT["blocks"]["stage"]
        last_start = spec["offset"] + spec["stride"] * (curve_codec.max_stages(LAYOUT) - 1)
        self.assertEqual(last_start + spec["count"], LAYOUT["slots"]["capacity_registers"])

    def test_full_slot_stays_inside_capacity(self):
        curve = dict(example("two-stage constant-pressure")["curve"])
        stage = curve["data"][0]
        curve["data"] = [dict(stage) for _ in range(curve_codec.max_stages(LAYOUT))]
        ops = curve_codec.encode(curve, LAYOUT)
        base = LAYOUT["slots"]["base_by_key_num"]["1"]
        last = max(o["address"] + len(o["registers"])
                   for o in ops if o["fc"] == "10" and o["address"] >= base)
        self.assertEqual(last - base, LAYOUT["slots"]["capacity_registers"])

    def test_too_many_stages_is_rejected(self):
        curve = dict(example("two-stage constant-pressure")["curve"])
        stage = curve["data"][0]
        curve["data"] = [dict(stage) for _ in range(19)]
        with self.assertRaises(CurveEncodingError):
            curve_codec.encode(curve, LAYOUT)


class Mode2AnomalyTests(unittest.TestCase):
    def test_mode_2_sends_five_registers_while_declaring_six(self):
        ex = example("mode 2 variable pressure")
        ops = curve_codec.encode(ex["curve"], LAYOUT)
        stage_ops = [o for o in ops
                     if o["fc"] == "10" and 2560 < o["address"] < 2560 + 167]
        self.assertTrue(stage_ops)
        for op in stage_ops:
            self.assertEqual(len(op["registers"]), 5)
            self.assertEqual(op["quantity"], 6)

    def test_mode_1_quantity_and_length_agree(self):
        ex = example("two-stage constant-pressure")
        ops = curve_codec.encode(ex["curve"], LAYOUT)
        for op in ops:
            if op["fc"] == "10":
                self.assertEqual(op["quantity"], len(op["registers"]))


class SlotRoundTripTests(unittest.TestCase):
    def _round_trip(self, curve):
        return curve_codec.decode(curve_codec.encode(curve, LAYOUT), LAYOUT)

    def test_round_trip_mode_1(self):
        curve = example("two-stage constant-pressure")["curve"]
        back = self._round_trip(curve)
        for key in ("mode", "keyNum", "callswitch", "changeswitch", "direct",
                    "water", "weight", "auto_link_open", "real_mode"):
            self.assertEqual(back[key], curve[key], "field %s" % key)
        self.assertEqual(len(back["data"]), len(curve["data"]))
        for got, want in zip(back["data"], curve["data"]):
            self.assertEqual(got["time"], want["time"])
            self.assertEqual(got["bar"], want["bar"])
            self.assertEqual(got["pressureFlowPriority"], want["pressureFlowPriority"])
            self.assertEqual(got["awaitTime"], want["awaitTime"])

    def test_round_trip_mode_1_flow_priority_stage(self):
        curve = example("single flow-priority stage")["curve"]
        back = self._round_trip(curve)
        self.assertEqual(back["keyNum"], 3)
        self.assertEqual(back["callswitch"], "1")
        self.assertEqual(back["weight"], 40)
        stage = back["data"][0]
        self.assertEqual(stage["time"], 30)
        self.assertEqual(stage["pressureFlowPriority"], 1)
        self.assertEqual(stage["flow"], 2.5)
        # bar is intentionally NOT preserved: mode 1 with pfp == 1 writes 0 into
        # the bar register, so the authored 9.0 bar never reaches the wire.
        self.assertEqual(stage["bar"], 0.0)

    def test_round_trip_mode_2(self):
        curve = example("mode 2 variable pressure")["curve"]
        back = self._round_trip(curve)
        self.assertEqual(back["mode"], "2")
        self.assertEqual(back["keyNum"], 2)
        self.assertEqual(back["water"], 30)
        self.assertEqual([s["time"] for s in back["data"]], [5, 20])
        self.assertEqual([s["flow"] for s in back["data"]], [3.5, 2.0])
        self.assertEqual(back["data"][0]["awaitTime"], 3)
        # mode 2 hard-zeroes the priority register, so it cannot come back
        for stage in back["data"]:
            self.assertTrue(stage["pressureFlowPriority_unrecoverable"])

    def test_round_trip_direct_mode(self):
        curve = dict(example("two-stage constant-pressure")["curve"])
        curve["direct"] = "1"
        back = self._round_trip(curve)
        self.assertEqual(back["direct"], "1")
        self.assertEqual(back["flow"], 4.0)


class FreeCurveTests(unittest.TestCase):
    def setUp(self):
        self.ex = example("free curve")
        self.curve = self.ex["curve"]
        self.ops = curve_codec.encode(self.curve, LAYOUT)
        self.blocks = [o for o in self.ops
                       if o["fc"] == "10" and len(o["registers"]) == 64]

    def test_eight_blocks_at_expected_addresses(self):
        self.assertEqual(len(self.blocks), 8)
        self.assertEqual([o["address"] for o in self.blocks],
                         self.ex["expected_block_addresses"])

    def test_block_8_does_not_overlap_block_1(self):
        """At the corrected numbers 1564 sits clear of 760..823."""
        self.assertEqual(self.blocks[7]["address"], 1564)
        self.assertGreater(self.blocks[7]["address"],
                           self.blocks[0]["address"] + LAYOUT["free_slot"]["num"])

    def test_quantity_matches_register_count(self):
        for op in self.blocks:
            self.assertEqual(len(op["registers"]), 64)
            self.assertEqual(op["quantity"], 64)

    def test_column_heads_match_vector(self):
        self.assertEqual(self.blocks[0]["registers"][:5], self.ex["expected_block_1_head"])
        self.assertEqual(self.blocks[6]["registers"][:5], self.ex["expected_block_7_head"])

    def test_trailer_matches_vector(self):
        trailer = self.ops[8:]
        self.assertEqual(trailer, self.ex["expected_trailer"])

    def test_coil_write_is_a_pulse(self):
        coils = [o for o in self.ops if o["fc"] == "05"]
        self.assertEqual([o["value"] for o in coils], [True, False])
        self.assertEqual({o["address"] for o in coils}, {158})

    def test_padding_zeroes_time_and_rflow(self):
        padded = curve_codec.pad_points(self.curve["points"], LAYOUT)
        self.assertEqual(len(padded), 128)
        self.assertEqual(padded[3]["time"], 0)
        self.assertEqual(padded[3]["rflow"], 0)
        self.assertEqual(padded[3]["bar"], 6.0)  # copied from the last authored point

    def test_free_round_trip_is_lossless_for_the_padded_series(self):
        back = curve_codec.decode(self.ops, LAYOUT)
        padded = curve_codec.pad_points(self.curve["points"], LAYOUT)
        self.assertEqual(back["mode"], "3")
        self.assertEqual(back["real_mode"], 4)
        self.assertEqual(back["callswitch"], "0")
        self.assertEqual(back["water"], 36)
        self.assertEqual(len(back["points"]), 128)
        for i, (got, want) in enumerate(zip(back["points"], padded)):
            self.assertEqual(got["bar"], float(want["bar"]), "point %d bar" % i)
            self.assertEqual(got["flow"], float(want["flow"]), "point %d flow" % i)
            self.assertEqual(got["rflow"], want["rflow"], "point %d rflow" % i)
            self.assertEqual(got["weight"], want["weight"], "point %d weight" % i)


class ValidationTests(unittest.TestCase):
    def _curve(self, **overrides):
        curve = dict(example("two-stage constant-pressure")["curve"])
        curve["data"] = [dict(s) for s in curve["data"]]
        curve.update(overrides)
        return curve

    def test_rejects_unknown_mode(self):
        with self.assertRaises(CurveEncodingError):
            curve_codec.encode(self._curve(mode="7"))

    def test_rejects_bad_key_num(self):
        with self.assertRaises(CurveEncodingError):
            curve_codec.encode(self._curve(keyNum=5))
        with self.assertRaises(CurveEncodingError):
            curve_codec.encode(self._curve(keyNum=0))

    def test_rejects_out_of_range_bar(self):
        curve = self._curve()
        curve["data"][0]["bar"] = 25.0
        with self.assertRaises(CurveEncodingError):
            curve_codec.encode(curve)

    def test_rejects_negative_bar(self):
        curve = self._curve()
        curve["data"][0]["bar"] = -1.0
        with self.assertRaises(CurveEncodingError):
            curve_codec.encode(curve)

    def test_rejects_out_of_range_time(self):
        curve = self._curve()
        curve["data"][0]["time"] = 100000
        with self.assertRaises(CurveEncodingError):
            curve_codec.encode(curve)

    def test_the_time_ceiling_is_the_machine_s_own(self):
        """65 s, not a round guess — the firmware wraps above it.

        `brew_state_machine` copies each stage with `* 1000` into a 16-bit
        register-file slot, so 65535 ms is the hard ceiling. 66 s becomes
        66000 & 0xFFFF = 464 ms. The old rail allowed 600 s, which encodes as
        10176 ms — a ten-minute stage delivered as a ten-second one, with no
        error anywhere. The rail is the only thing standing between an author
        and that, because the machine validates nothing it is sent.
        """
        self.assertEqual(LAYOUT["ranges"]["time_s"], [0, 65])
        self.assertEqual(LAYOUT["ranges"]["awaitTime_s"], [0, 65])

        for seconds, wraps in ((65, False), (66, True), (600, True)):
            curve = self._curve()
            curve["data"][0]["time"] = seconds
            with self.subTest(time=seconds):
                if wraps:
                    with self.assertRaises(CurveEncodingError):
                        curve_codec.encode(curve)
                else:
                    curve_codec.encode(curve)  # must not raise

    def test_await_time_has_the_same_ceiling_as_time(self):
        """Offset +3 gets the same `* 1000` into the same 16-bit slot."""
        curve = self._curve()
        curve["data"][0]["awaitTime"] = 66
        with self.assertRaises(CurveEncodingError):
            curve_codec.encode(curve)

    def test_rejects_out_of_range_water(self):
        with self.assertRaises(CurveEncodingError):
            curve_codec.encode(self._curve(water=99999))

    def test_rejects_out_of_range_weight(self):
        with self.assertRaises(CurveEncodingError):
            curve_codec.encode(self._curve(callswitch="1", weight=5000))

    def test_rejects_out_of_range_pressure_flow_priority(self):
        curve = self._curve()
        curve["data"][0]["pressureFlowPriority"] = 9
        with self.assertRaises(CurveEncodingError):
            curve_codec.encode(curve)

    def test_rejects_a_zero_brew_target_in_volume_mode(self):
        # . The machine accepts this and then silently refuses to brew,
        # so the encoder has to be the thing that says no.
        with self.assertRaises(CurveEncodingError) as caught:
            curve_codec.encode(self._curve(callswitch=0, water=0, weight=0))
        self.assertIn("water", str(caught.exception))

    def test_rejects_a_zero_brew_target_in_weight_mode(self):
        with self.assertRaises(CurveEncodingError) as caught:
            curve_codec.encode(self._curve(callswitch=1, water=0, weight=0))
        self.assertIn("weight", str(caught.exception))

    def test_allows_a_zero_on_the_inactive_axis(self):
        # The encoder hard-zeroes whichever axis is not live, so a zero there is
        # the normal case and must not be refused.
        curve_codec.encode(self._curve(callswitch=0, water=36, weight=0))
        curve_codec.encode(self._curve(callswitch=1, water=0, weight=40))

    def test_rejects_out_of_range_real_mode(self):
        with self.assertRaises(CurveEncodingError):
            curve_codec.encode(self._curve(real_mode=9))

    def test_rejects_free_curve_with_too_many_points(self):
        points = [{"bar": 1.0, "flow": 1.0, "rflow": 0, "weight": 0, "time": 0}] * 129
        with self.assertRaises(CurveEncodingError):
            curve_codec.encode({"mode": "3", "points": points})

    def test_rejects_free_curve_with_no_points(self):
        with self.assertRaises(CurveEncodingError):
            curve_codec.encode({"mode": "3", "points": []})

    def test_rejects_out_of_range_free_point_bar(self):
        points = [{"bar": 99.0, "flow": 1.0, "rflow": 0, "weight": 0, "time": 0}]
        with self.assertRaises(CurveEncodingError):
            curve_codec.encode({"mode": "3", "points": points})


class DirectAndEmptyBodyTests(unittest.TestCase):
    def test_direct_body_is_five_registers_flow_third(self):
        curve = dict(example("two-stage constant-pressure")["curve"])
        curve["direct"] = "1"
        ops = curve_codec.encode(curve, LAYOUT)
        body = ops[1]
        self.assertEqual(body["address"], 2048 + 8)
        self.assertEqual(body["registers"], [0, 0, 40, 0, 1])
        self.assertEqual(body["quantity"], 5)

    def test_empty_data_writes_placeholder(self):
        curve = dict(example("two-stage constant-pressure")["curve"])
        curve["data"] = []
        ops = curve_codec.encode(curve, LAYOUT)
        self.assertEqual(ops[1]["registers"], [0, 0, 0, 0, 1, 0])
        self.assertEqual(ops[1]["quantity"], 6)


class ReadBackBlockTests(unittest.TestCase):
    """the read-back curve validation — decoding a slot read off the machine, against hardware truth.

    Every other test in this file checks the codec against the official app's behaviour.
    These check it against a **real machine**: the curve that was resident on
    the owner's shortcut key 2, read back over FC03 in Run 09, and then
    independently confirmed by watching the machine actually run it.
    """

    def registers(self):
        return list(READ_BACK["registers"])

    def test_vector_is_the_capture_not_a_summary(self):
        """The fixture must be the full 167-register slot, or it proves less.

        A vector trimmed to the interesting 32 registers would still decode, and
        would stop exercising the thing most likely to break: walking to an end
        marker across a long zero tail.
        """
        self.assertEqual(len(READ_BACK["registers"]), 167)
        self.assertEqual(READ_BACK["base"], 2560)
        self.assertEqual(READ_BACK["evidence_source"], "hardware")

    def test_block_rewindows_to_the_expected_ops(self):
        ops = curve_codec.slot_block_to_ops(self.registers(), 2, LAYOUT)
        self.assertEqual(ops, READ_BACK["expected_ops"])

    def test_decodes_to_the_resident_slot_2_profile(self):
        self.assertEqual(
            curve_codec.decode_slot_from_block(self.registers(), 2, LAYOUT),
            READ_BACK["expected_curve"],
        )

    def test_decoded_pressures_are_the_plateaus_measured_on_hardware(self):
        """1.0 / 8.0 / 6.0 bar — read off the registers, then seen on the machine.

        The blind-basket shot in Run 09 §3c traced exactly these three plateaus
        while running this profile. This is the assertion that makes the whole
        file a hardware validation rather than a self-consistency check.
        """
        curve = curve_codec.decode_slot_from_block(self.registers(), 2, LAYOUT)
        self.assertEqual([s["bar"] for s in curve["data"]], [1.0, 8.0, 6.0])
        self.assertEqual([s["time"] for s in curve["data"]], [10, 10, 50])
        # Stage 0's wait is the ~8 s at zero pressure between pre-infusion and
        # the ramp — the machine's "10 second bloom wait", in a register.
        self.assertEqual([s["awaitTime"] for s in curve["data"]], [10, 0, 0])
        # 36 g, the target that stopped the empty-basket shot at 36.3 g (§3b).
        self.assertEqual(curve["weight"], 36)
        self.assertEqual(curve["callswitch"], "1")

    def test_contiguous_slicing_mis_columns_and_is_why_this_path_exists(self):
        """The bug this fixes, pinned so it cannot come back.

        Slicing the block at stride 6 instead of re-windowing at stride 9 keeps
        stage 0 correct and quietly shifts every stage after it. That is the
        worst available failure: the decode still looks like a profile.
        """
        regs = self.registers()
        naive = [{"fc": "10", "address": 2560, "quantity": 7, "registers": regs[0:7]}]
        for i in range(3):
            low = 8 + 6 * i
            naive.append({
                "fc": "10", "address": 2568 + 6 * i, "quantity": 6,
                "registers": regs[low:low + 6],
            })
        bars = [s["bar"] for s in curve_codec.decode_slot_recipe(naive, LAYOUT)["data"]]
        self.assertEqual(bars, READ_BACK["naive_contiguous_decode_bars"])
        self.assertNotEqual(bars, [1.0, 8.0, 6.0])

    def test_round_trips_back_to_the_same_registers(self):
        """Decode then re-encode must reproduce the machine's own block.

        The strongest single check available here: it closes the loop against
        registers nobody in this project wrote.
        """
        curve = curve_codec.decode_slot_from_block(self.registers(), 2, LAYOUT)
        curve["real_mode"] = 1   # not in the block; see below
        reencoded = [o for o in curve_codec.encode_slot_recipe(curve, LAYOUT)
                     if o["fc"] == "10"]
        self.assertEqual(reencoded, READ_BACK["expected_ops"])

    def test_display_mode_is_not_recoverable_from_a_block(self):
        """register 87+k is outside the slot, so the decoder must not invent it."""
        curve = curve_codec.decode_slot_from_block(self.registers(), 2, LAYOUT)
        self.assertNotIn("real_mode", curve)

    def test_an_unwritten_slot_is_refused_not_decoded(self):
        """Keys 1, 3 and 4 read all-zero on the owner's machine.

        Decoding one would produce a brew-by-weight direct-extraction recipe
        with a 0 g target — plausible-looking, and precisely the zero-target
        profile the machine accepts and then refuses to brew.
        """
        for key in (1, 3, 4):
            with self.assertRaises(EmptySlotError):
                curve_codec.decode_slot_from_block([0] * 167, key, LAYOUT)

    def test_empty_slot_error_is_catchable_as_an_encoding_error(self):
        self.assertTrue(issubclass(EmptySlotError, CurveEncodingError))

    def test_a_block_with_no_end_marker_is_refused(self):
        """Never terminate on "ran out of registers" — that would truncate."""
        regs = self.registers()
        regs[30] = 0                      # clear the only end marker
        with self.assertRaises(CurveEncodingError):
            curve_codec.decode_slot_from_block(regs, 2, LAYOUT)

    def test_a_short_block_is_refused(self):
        with self.assertRaises(CurveEncodingError):
            curve_codec.decode_slot_from_block([0, 1, 1, 1, 0, 36, 0], 2, LAYOUT)

    def test_bad_key_num_is_refused(self):
        with self.assertRaises(CurveEncodingError):
            curve_codec.decode_slot_from_block(self.registers(), 5, LAYOUT)

    def test_walk_stops_at_the_end_marker_not_at_the_first_zero_stage(self):
        """A zeroed stage window mid-recipe must not be read as the end.

        Only the marker ends the walk. Nothing in the observed profile exercises
        this, so it is constructed: a middle stage of all zeros, with the marker
        still on the third record.
        """
        regs = [0] * 167
        regs[1] = regs[2] = regs[3] = 1
        regs[5] = 36
        regs[8], regs[9] = 5, 20          # stage 0
        # stage 1's window (17..22) stays entirely zero
        regs[26], regs[27], regs[30] = 40, 70, 1   # stage 2, end marker
        curve = curve_codec.decode_slot_from_block(regs, 2, LAYOUT)
        self.assertEqual(len(curve["data"]), 3)
        self.assertEqual([s["bar"] for s in curve["data"]], [2.0, 0.0, 7.0])


def _rtu_frame(op) -> str:
    """One op as the vendor puts it on the wire: slave 1, PDU, CRC low first."""
    if op["fc"] == "10":
        body = (
            bytes([1, 0x10])
            + op["address"].to_bytes(2, "big")
            + op["quantity"].to_bytes(2, "big")
            + bytes([2 * len(op["registers"])])
            + b"".join(r.to_bytes(2, "big") for r in op["registers"])
        )
    else:
        body = bytes([1, 0x06]) + op["address"].to_bytes(2, "big") + op["value"].to_bytes(2, "big")
    return (body + crc16.crc16_modbus_bytes(body)).hex()


class CapturedUploadTests(unittest.TestCase):
    """the curve-upload work: every slot-1 upload the vendor app sent on 2026-09-26.

    Unlike `examples`, these came off the wire and each one ran on the machine,
    so matching them byte for byte (CRC included) is the bar for our app sending
    its own curve.
    """

    UPLOADS = LAYOUT["captured_uploads"]["uploads"]

    def test_all_six_distinct_uploads_are_present(self):
        self.assertEqual(len(self.UPLOADS), 6)

    def test_encoder_reproduces_the_ops(self):
        for upload in self.UPLOADS:
            with self.subTest(upload=upload["name"]):
                self.assertEqual(curve_codec.encode(upload["curve"], LAYOUT), upload["ops"])

    def test_framed_ops_are_the_captured_bytes(self):
        for upload in self.UPLOADS:
            with self.subTest(upload=upload["name"]):
                framed = [_rtu_frame(op) for op in curve_codec.encode(upload["curve"], LAYOUT)]
                self.assertEqual(framed, upload["frames"])

    def test_every_upload_is_followed_by_the_0096_press_pair(self):
        on = bytes.fromhex("01050096ff00")
        off = bytes.fromhex("010500960000")
        expected = [(on + crc16.crc16_modbus_bytes(on)).hex(), (off + crc16.crc16_modbus_bytes(off)).hex()]
        for upload in self.UPLOADS:
            with self.subTest(upload=upload["name"]):
                self.assertEqual(upload["then_start"], expected)


if __name__ == "__main__":
    unittest.main()

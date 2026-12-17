#!/usr/bin/env python3
"""Tests for tools/ai_curve_decode.py.

Run from the worktree root::

    python3 -m unittest discover -s tools -p 'test_*.py' -t .

The worked examples are driven off ``tests/vectors/ai-curve-generator.json``,
and the rules those examples exercise are *also* asserted directly here with
inline literals. That is deliberate duplication: the vector file is the record,
and these are the arithmetic a human checked by hand against the assembly.
"""

import json
import os
import sys
import unittest

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))

import ai_curve_decode  # noqa: E402
from ai_curve_decode import DecodeParameters, Stage, decode_stages  # noqa: E402


VECTOR_PATH = os.path.join(
    os.path.dirname(os.path.dirname(os.path.abspath(__file__))),
    "tests", "vectors", "ai-curve-generator.json")

with open(VECTOR_PATH) as handle:
    VECTORS = json.load(handle)


def outputs_for(example):
    if "outputs_fill" in example:
        fill = example["outputs_fill"]
        return [fill["value"]] * fill["count"]
    outputs = list(example["outputs"])
    padding = example.get("pad_to", len(outputs)) - len(outputs)
    return outputs + [0.0] * max(0, padding)


def parameters_for(example):
    return DecodeParameters(**example.get("parameters", {}))


class WorkedExampleTests(unittest.TestCase):
    """Every example in the vector file, decoded and compared field by field."""

    def test_examples_match_the_vector_file(self):
        for example in VECTORS["examples"]:
            with self.subTest(example["name"]):
                stages = decode_stages(outputs_for(example), parameters_for(example))

                if "stage_count" in example:
                    self.assertEqual(len(stages), example["stage_count"])
                    for stage in stages:
                        self.assertEqual(
                            {k: round(v, 9) for k, v in stage.as_dict().items()},
                            example["every_stage"])
                    continue

                expected = example["stages"]
                self.assertEqual(len(stages), len(expected))
                for index, (actual, wanted) in enumerate(zip(stages, expected)):
                    for field in ("time", "bar", "flow", "awaitTime"):
                        self.assertAlmostEqual(
                            actual.as_dict()[field], wanted[field], places=9,
                            msg="stage %d field %s" % (index, field))


class LayoutTests(unittest.TestCase):
    """The reading this whole issue was for: 60 = 20 x 3."""

    def test_stride_and_cap_agree_with_the_output_width(self):
        # The vendor's own guard (cmp #0x14) and the model's output width are
        # consistent only under stride 3. If a future reading proposes a
        # different stride, this is the arithmetic it has to explain away.
        self.assertEqual(
            VECTORS["model"]["output_shape"][1],
            ai_curve_decode.MAX_STAGES * ai_curve_decode.STRIDE)

    def test_each_stage_consumes_three_consecutive_outputs(self):
        outputs = [
            1.0, 2.0, 3.0,
            4.0, 5.0, 6.0,
        ] + [0.0] * 54
        stages = decode_stages(outputs)
        self.assertEqual(len(stages), 2)
        self.assertEqual((stages[0].time, stages[0].bar, stages[0].flow), (1.0, 2.0, 3.0))
        self.assertEqual((stages[1].time, stages[1].bar, stages[1].flow), (4.0, 5.0, 6.0))

    def test_a_full_buffer_stops_at_the_cap_not_past_it(self):
        self.assertEqual(len(decode_stages([1.0] * 60)), 20)

    def test_a_short_buffer_stops_at_the_buffer(self):
        # Both length checks exist in the assembly (0x173cd20 and 0x173cd64) and
        # a partial trailing triple must not be read.
        self.assertEqual(len(decode_stages([1.0] * 8)), 2)


class TerminationTests(unittest.TestCase):
    """The rule that is easiest to get backwards."""

    def test_both_elements_small_ends_the_list(self):
        outputs = [1.0, 5.0, 1.0, 0.01, 5.0, 0.01, 9.0, 9.0, 9.0] + [0.0] * 51
        self.assertEqual(len(decode_stages(outputs)), 1)

    def test_a_small_time_alone_does_not_end_the_list(self):
        outputs = [0.001, 5.0, 4.0] + [0.0] * 57
        stages = decode_stages(outputs)
        self.assertEqual(len(stages), 1)
        self.assertEqual(stages[0].flow, 4.0)

    def test_a_small_flow_alone_does_not_end_the_list(self):
        outputs = [7.0, 5.0, 0.001] + [0.0] * 57
        stages = decode_stages(outputs)
        self.assertEqual(len(stages), 1)
        self.assertEqual(stages[0].time, 7.0)

    def test_the_threshold_is_inclusive(self):
        # `b.lt` on `fcmp 0.01, value` continues only when 0.01 < value, so a
        # value of exactly 0.01 is terminal, not kept.
        self.assertEqual(decode_stages([0.01, 5.0, 0.01] + [0.0] * 57), [])


class FlowClampTests(unittest.TestCase):

    def test_the_cap_conserves_the_stage_water_volume(self):
        stages = decode_stages([4.0, 9.0, 8.0] + [0.0] * 57,
                               DecodeParameters(flow_scale=2.0))
        self.assertEqual(stages[0].flow, 12.0)
        self.assertAlmostEqual(stages[0].time, 4.0 * 16.0 / 12.0, places=9)
        # The whole point of the rescale: same water, delivered slower.
        self.assertAlmostEqual(stages[0].await_time, 4.0 * 16.0, places=9)

    def test_flow_between_epsilon_and_floor_is_snapped_up(self):
        stages = decode_stages([2.0, 6.0, 0.05] + [0.0] * 57)
        self.assertEqual(stages[0].flow, 0.1)

    def test_flow_at_or_below_epsilon_is_left_alone(self):
        stages = decode_stages([2.0, 6.0, 0.0005] + [0.0] * 57)
        self.assertEqual(stages[0].flow, 0.0005)

    def test_flow_already_over_the_floor_is_untouched(self):
        stages = decode_stages([2.0, 6.0, 0.5] + [0.0] * 57)
        self.assertEqual(stages[0].flow, 0.5)

    def test_negative_flow_is_clamped_before_the_floor_applies(self):
        # max(0, x) runs first, so a negative becomes 0.0 and then sits below
        # floor_epsilon — it must NOT be snapped up to 0.1.
        stages = decode_stages([4.0, 6.0, -1.0] + [0.0] * 57)
        self.assertEqual(stages[0].flow, 0.0)


class WaterBudgetTests(unittest.TestCase):

    def test_the_overrunning_stage_is_trimmed_to_what_is_left(self):
        stages = decode_stages(
            [10.0, 6.0, 2.0, 10.0, 7.0, 2.0] + [0.0] * 54,
            DecodeParameters(water_trigger=36.0))
        self.assertEqual(stages[0].time, 10.0)
        self.assertEqual(stages[1].time, 8.0)
        self.assertEqual(stages[1].await_time, 16.0)

    def test_the_budget_trims_but_does_not_terminate(self):
        # Faithful to the assembly, and near-certainly not intended: once the
        # budget is spent the loop keeps going and emits zero-length stages.
        # Pinned so that a future "fix" is a deliberate decision, not a drift.
        stages = decode_stages(
            [10.0, 6.0, 2.0, 10.0, 7.0, 2.0, 10.0, 8.0, 2.0] + [0.0] * 51,
            DecodeParameters(water_trigger=36.0))
        self.assertEqual(len(stages), 3)
        self.assertEqual(stages[2].time, 0.0)
        self.assertEqual(stages[2].await_time, 0.0)

    def test_no_budget_means_no_trimming(self):
        stages = decode_stages([10.0, 6.0, 2.0, 10.0, 7.0, 2.0] + [0.0] * 54)
        self.assertEqual(stages[1].time, 10.0)

    def test_trigger_and_target_are_separate_slots(self):
        # The comparison reads fp-280 and the subtraction reads fp-0xd0. They
        # may hold the same number in practice, but the decoder must not assume
        # it — a trigger below the target trims to the target, not to itself.
        stages = decode_stages(
            [10.0, 6.0, 2.0, 10.0, 7.0, 2.0] + [0.0] * 54,
            DecodeParameters(water_trigger=25.0, water_target=40.0))
        self.assertEqual(stages[1].time, 10.0)
        self.assertEqual(stages[1].await_time, 20.0)


class BarTests(unittest.TestCase):

    def test_bar_is_passed_through_raw(self):
        # Including values no espresso machine should see. The vendor stores the
        # unclamped element; whatever clamping happens, it does not happen here.
        for value in (-2.0, 0.0, 0.5, 25.0):
            stages = decode_stages([1.0, value, 1.0] + [0.0] * 57)
            self.assertEqual(stages[0].bar, value)

    def test_bar_does_not_participate_in_termination(self):
        # Only elements 0 and 2 are tested. A zero bar must not end the list.
        stages = decode_stages([5.0, 0.0, 2.0] + [0.0] * 57)
        self.assertEqual(len(stages), 1)


class StageTests(unittest.TestCase):

    def test_await_time_carries_the_volume_increment_not_a_time(self):
        # The name is the vendor's; the value is water. Pinned so nobody
        # "corrects" the decoder into reporting a duration here.
        stages = decode_stages([4.0, 6.0, 3.0] + [0.0] * 57)
        self.assertEqual(stages[0].await_time, 12.0)
        self.assertNotEqual(stages[0].await_time, stages[0].time)

    def test_equality_and_dict_round_trip(self):
        stage = Stage(time=1.0, bar=2.0, flow=3.0, await_time=4.0)
        self.assertEqual(stage, Stage(1.0, 2.0, 3.0, 4.0))
        self.assertNotEqual(stage, Stage(1.0, 2.0, 3.0, 5.0))
        self.assertEqual(
            stage.as_dict(),
            {"time": 1.0, "bar": 2.0, "flow": 3.0, "awaitTime": 4.0})


class EmptyInputTests(unittest.TestCase):

    def test_an_all_zero_output_decodes_to_nothing(self):
        # This is the model's own "invalid output" case, which the app detects
        # separately (sum(|out|) <= 0.1) before ever calling the decode.
        self.assertEqual(decode_stages([0.0] * 60), [])

    def test_an_empty_buffer_decodes_to_nothing(self):
        self.assertEqual(decode_stages([]), [])


if __name__ == "__main__":
    unittest.main()

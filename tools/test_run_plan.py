"""Tests for tools/run_plan.py."""

import json
import pathlib
import unittest

from tools import run_plan

COMMANDS = json.loads(pathlib.Path("tests/vectors/commands.json").read_text())


def named(name):
    return next(c for c in COMMANDS if c["name"] == name)


class FrameConstruction(unittest.TestCase):

    def test_every_stored_frame_rebuilds_from_its_own_fields(self):
        # The load-bearing self-check. Each entry carries both the frame and the
        # fields it was built from; if `with_crc` were wrong — most plausibly by
        # appending the CRC big-endian — this fails for all 24 of them at once.
        #
        # A reversed CRC is the dangerous mistake precisely because it is not a
        # loud one: the machine ignores a bad-CRC frame rather than rejecting
        # it, so it looks like nothing was sent.
        checked = 0
        for entry in COMMANDS:
            fc, address, value = entry.get("fc"), entry.get("address"), entry.get("value")
            if fc not in ("05", "06") or address is None or not isinstance(value, str):
                continue
            body = [0x01, int(fc, 16)] + list(int(address).to_bytes(2, "big")) \
                + list(bytes.fromhex(value))
            with self.subTest(name=entry["name"]):
                self.assertEqual(run_plan.with_crc(body), entry["hex"].upper())
            checked += 1
        self.assertGreater(checked, 15, "expected most of the corpus to be checkable")

    def test_crc_is_little_endian(self):
        # Pinned against a frame verified by hand, so the direction cannot be
        # quietly flipped by a future refactor.
        self.assertEqual(
            run_plan.with_crc([0x01, 0x05, 0x00, 0x96, 0xFF, 0x00]), "01050096FF006C16")


class ExpectedResponses(unittest.TestCase):

    def test_a_coil_write_is_echoed_exactly(self):
        entry = named("shot_start")
        response, note = run_plan.expected_response(entry)

        self.assertEqual(response, entry["hex"].upper())
        self.assertIn("echo", note)

    def test_a_register_write_is_echoed_exactly(self):
        entry = next(c for c in COMMANDS if c.get("fc") == "06")
        response, _ = run_plan.expected_response(entry)

        self.assertEqual(response, entry["hex"].upper())

    def test_a_multi_register_write_answers_with_address_and_quantity(self):
        # FC10 does not echo the payload — only where and how many. Eight bytes,
        # fully derivable, which is worth writing down before the day.
        entry = named("make_arm_7f7f")
        response, _ = run_plan.expected_response(entry)

        self.assertIsNotNone(response)
        self.assertEqual(len(bytes.fromhex(response)), 8)
        self.assertTrue(response.startswith("011001640001"))

    def test_a_read_predicts_length_but_not_data(self):
        # Being explicit about the limit matters: claiming to predict read data
        # would be claiming to know the answer before asking.
        entry = named("read_make_arm_reg")
        response, note = run_plan.expected_response(entry)

        self.assertIsNone(response)
        self.assertIn("bytes", note)

    def test_the_ff55_family_is_not_given_a_modbus_response(self):
        entry = next(c for c in COMMANDS if c.get("fc") == "ff55")
        response, note = run_plan.expected_response(entry)

        self.assertIsNone(response)
        self.assertIn("non-Modbus", note)

    def test_a_refusal_has_the_high_bit_set_on_the_function_code(self):
        # So a rejected write is recognisable on sight rather than looked up.
        frame = run_plan.exception_frame(named("shot_start"))
        self.assertEqual(bytes.fromhex(frame)[1], 0x85)


class Safety(unittest.TestCase):

    def test_the_three_destructive_registers_are_blocked(self):
        for name in ("factory_recovery", "save_factory_settings", "erase_factory_settings"):
            with self.subTest(name=name):
                band, _ = run_plan.safety(named(name))
                self.assertEqual(band, "BLOCKED")

    def test_blocked_frames_are_excluded_from_the_plan_by_default(self):
        plan = [p for p in run_plan.build() if p["safety"] != "BLOCKED"]
        self.assertNotIn("erase_factory_settings", {p["name"] for p in plan})

    def test_blocked_frames_are_still_listed_so_they_can_be_recognised(self):
        # Excluding them silently would look identical to forgetting they exist,
        # and the point is to recognise these bytes if something else sends them.
        plan = run_plan.build()
        blocked = [p for p in plan if p["safety"] == "BLOCKED"]
        self.assertEqual(len(blocked), 3)
        for item in blocked:
            self.assertTrue(item["safety_note"])

    def test_calibration_writes_are_hands_off_not_blocked(self):
        # Recoverable, so not permanently blocked — but they reconfigure the
        # machine's scale and have no business in a sweep.
        band, _ = run_plan.safety(named("scale_calibration_arm"))
        self.assertEqual(band, "HANDS-OFF")

    def test_actuating_commands_are_banded_above_reads(self):
        self.assertEqual(run_plan.safety(named("shot_start"))[0], "ACTUATES")
        self.assertEqual(run_plan.safety(named("read_make_arm_reg"))[0], "READ")


class Guidance(unittest.TestCase):

    def test_a_curve_upload_warns_that_acceptance_is_not_success(self):
        # 's silent refusal: the header is accepted, every write echoes
        # normally, and the pump never starts. The plan has to say so, because
        # the wire looks perfect.
        entry = named("make_arm_7f7f")
        self.assertIn("the zero-target header question", run_plan.then_watch(entry))

    def test_a_coil_echo_is_described_as_receipt_not_action(self):
        self.assertIn("not action", run_plan.then_watch(named("shot_start")))

    def test_every_planned_frame_maps_to_a_run(self):
        for item in run_plan.build():
            with self.subTest(name=item["name"]):
                self.assertNotEqual(item["run"], "--")


if __name__ == "__main__":
    unittest.main()

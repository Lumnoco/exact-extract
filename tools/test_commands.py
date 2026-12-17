"""Tests for tools/crc16.py against the tests/vectors/commands.json corpus.

Run from the repo root:

    python3 -m unittest discover -s tools -p 'test_*.py' -t .
"""

import json
import os
import sys
import unittest

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))

from crc16 import (  # noqa: E402
    append_crc,
    check_ff55_frame,
    check_frame,
    crc16_modbus,
    crc16_modbus_bytes,
    ff55_frame,
    make_command,
    split_frame,
    sum8,
    upplow_byte,
)

REPO_ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
CORPUS_PATH = os.path.join(REPO_ROOT, "tests", "vectors", "commands.json")

# The two frames we know independently of anything in this repo: they appear
# verbatim as string literals in the recovered Dart object pool and are quoted
# in docs/04-protocol.md.
KNOWN_GOOD = {
    "start shot": "01050096FF006C16",
    "stop shot": "0105009600002DE6",
}

REQUIRED_KEYS = {
    "name", "description", "hex", "fc", "address",
    "value", "actuating", "confidence", "evidence",
}

# The STM32's FC03 handler drops any read asking for more than this, silently
#. Reads, not writes: FC10 has its own length gate.
FC03_MAX_QUANTITY = 64


def load_corpus():
    with open(CORPUS_PATH, encoding="utf-8") as fh:
        return json.load(fh)


class TestKnownGoodFrames(unittest.TestCase):
    """(b) crc16.py must reproduce the two independently-known frames."""

    def test_start_shot_crc(self):
        self.assertEqual(append_crc("01050096FF00"), KNOWN_GOOD["start shot"])

    def test_stop_shot_crc(self):
        self.assertEqual(append_crc("0105009600"  "00"), KNOWN_GOOD["stop shot"])

    def test_known_good_frames_validate(self):
        for label, frame in KNOWN_GOOD.items():
            with self.subTest(frame=label):
                self.assertTrue(check_frame(frame))

    def test_make_command_rebuilds_known_frames(self):
        self.assertEqual(make_command("05", 0x0096, "FF00"), KNOWN_GOOD["start shot"])
        self.assertEqual(make_command("05", 0x0096, "0000"), KNOWN_GOOD["stop shot"])

    def test_residue_of_valid_frame_is_zero(self):
        # Standard Modbus property: CRC over payload+CRC == 0.
        for frame in KNOWN_GOOD.values():
            self.assertEqual(crc16_modbus(frame), 0)

    def test_crc_is_little_endian_on_the_wire(self):
        payload, transmitted = split_frame(KNOWN_GOOD["start shot"])
        self.assertEqual(crc16_modbus(payload), transmitted)
        self.assertEqual(crc16_modbus_bytes(payload), bytes.fromhex("6C16"))

    def test_corrupted_frame_fails(self):
        bad = "01050096FF006C17"
        self.assertFalse(check_frame(bad))


class TestCrcPrimitives(unittest.TestCase):
    def test_empty_input_is_init_value(self):
        self.assertEqual(crc16_modbus(b""), 0xFFFF)

    def test_accepts_bytes_and_hex_equivalently(self):
        self.assertEqual(crc16_modbus("01050096FF00"),
                         crc16_modbus(bytes.fromhex("01050096FF00")))

    def test_hex_whitespace_is_ignored(self):
        self.assertEqual(crc16_modbus("01 05 0096 FF00"),
                         crc16_modbus("01050096FF00"))

    def test_odd_length_hex_rejected(self):
        with self.assertRaises(ValueError):
            crc16_modbus("0105096")

    def test_upplow_byte(self):
        self.assertEqual(upplow_byte(0x96), "0096")
        self.assertEqual(upplow_byte(1631), "065F")
        with self.assertRaises(ValueError):
            upplow_byte(0x10000)

    def test_make_command_fc10_byte_count(self):
        # 1 register -> byte count 02, data 7F7F
        frame = make_command("10", 0x0164, quantity=1, data=[0x7F7F])
        self.assertTrue(frame.startswith("011001640001027F7F"))
        self.assertTrue(check_frame(frame))


class TestFf55Family(unittest.TestCase):
    """The non-Modbus side channel uses an 8-bit sum, not CRC-16."""

    def test_observed_frames_check_out(self):
        for frame in ("FF55FFFF83000100D7", "FF55FFFF83000101D8"):
            with self.subTest(frame=frame):
                self.assertTrue(check_ff55_frame(frame))

    def test_builder_reproduces_observed_frames(self):
        self.assertEqual(ff55_frame("83", "00"), "FF55FFFF83000100D7")
        self.assertEqual(ff55_frame("83", "01"), "FF55FFFF83000101D8")

    def test_leading_ff_is_not_summed(self):
        # sum covers 0x55 .. end of value, excluding the leading 0xFF.
        self.assertEqual(sum8("55FFFF83000100"), 0xD7)

    def test_corrupted_ff55_fails(self):
        self.assertFalse(check_ff55_frame("FF55FFFF83000100D8"))


class TestCorpusIntegrity(unittest.TestCase):
    """(c) the JSON corpus is well-formed and internally consistent."""

    @classmethod
    def setUpClass(cls):
        cls.corpus = load_corpus()

    def test_is_non_empty_list(self):
        self.assertIsInstance(self.corpus, list)
        self.assertGreater(len(self.corpus), 0)

    def test_every_entry_has_required_keys(self):
        for entry in self.corpus:
            with self.subTest(name=entry.get("name")):
                self.assertTrue(REQUIRED_KEYS.issubset(entry.keys()),
                                f"missing: {REQUIRED_KEYS - set(entry.keys())}")

    def test_names_are_unique(self):
        names = [e["name"] for e in self.corpus]
        dupes = {n for n in names if names.count(n) > 1}
        self.assertEqual(dupes, set(), f"duplicate names: {dupes}")

    def test_hex_is_uppercase_and_even_length(self):
        for entry in self.corpus:
            with self.subTest(name=entry["name"]):
                h = entry["hex"]
                self.assertEqual(h, h.upper(), "hex must be uppercase")
                self.assertEqual(len(h) % 2, 0, "hex must be whole bytes")
                bytes.fromhex(h)  # raises if not valid hex

    def test_confidence_is_a_known_label(self):
        # The closed four-value scale from the open-questions manifest. Was
        # {high, medium-high, medium, low} — one of five overlapping
        # vocabularies across the corpus, which made ranking 151 claims by
        # "needs testing" impossible.
        allowed = {"confirmed", "likely", "possible", "guess"}
        for entry in self.corpus:
            with self.subTest(name=entry["name"]):
                self.assertIn(entry["confidence"], allowed)

    def test_every_command_says_how_we_know_it(self):
        # `confidence` is how sure we are of the conclusion; `evidence_source`
        # is how we know. Both are needed, and the second is the one that says
        # whether a hardware session still has to check it.
        # `our-firmware-re` is the machine's own code. It
        # ranks above `our-static-analysis` -- reading the STM32 image is not
        # exposed to the telemetry-semantics work trap, where a claim is true about the app and
        # false about the machine -- but it is still static, and still needs a
        # session.
        allowed = {
            "our-live-capture", "our-static-analysis", "our-firmware-re",
            "third-party-live", "inference",
        }
        for entry in self.corpus:
            with self.subTest(name=entry["name"]):
                self.assertIn(entry["evidence_source"], allowed)

    def test_actuating_is_boolean(self):
        for entry in self.corpus:
            with self.subTest(name=entry["name"]):
                self.assertIsInstance(entry["actuating"], bool)

    def test_evidence_is_non_trivial(self):
        for entry in self.corpus:
            with self.subTest(name=entry["name"]):
                self.assertGreater(len(entry["evidence"].strip()), 20)

    # --- (a) the real cross-check -------------------------------------

    def test_every_modbus_frame_crc_validates(self):
        """A frame whose CRC does not validate means it was mis-transcribed.

        If this fails, go back to the capture and re-read the frame -- do not
        delete the case.
        """
        checked = 0
        for entry in self.corpus:
            if entry["fc"] == "ff55":
                continue
            with self.subTest(name=entry["name"], hex=entry["hex"]):
                self.assertTrue(
                    check_frame(entry["hex"]),
                    f"CRC mismatch for {entry['name']} ({entry['hex']}) -- "
                    "re-read the capture, this frame is mis-transcribed",
                )
            checked += 1
        self.assertGreater(checked, 20, "corpus lost most of its Modbus frames")

    def test_every_ff55_frame_checksum_validates(self):
        for entry in self.corpus:
            if entry["fc"] != "ff55":
                continue
            with self.subTest(name=entry["name"], hex=entry["hex"]):
                self.assertTrue(check_ff55_frame(entry["hex"]))

    def test_frame_fields_agree_with_the_bytes(self):
        """slave/fc/address/quantity in the JSON must match the hex."""
        for entry in self.corpus:
            if entry["fc"] == "ff55":
                continue
            with self.subTest(name=entry["name"]):
                raw = bytes.fromhex(entry["hex"])
                self.assertEqual(raw[0], 0x01, "slave address must be 01")
                self.assertEqual(f"{raw[1]:02X}", entry["fc"].upper())
                self.assertEqual((raw[2] << 8) | raw[3], entry["address"])
                if entry.get("quantity") is not None and entry["fc"] in ("01", "03", "10"):
                    self.assertEqual((raw[4] << 8) | raw[5], entry["quantity"])
                if entry["fc"] in ("05", "06"):
                    self.assertEqual(raw[4:6].hex().upper(), entry["value"].upper())

    def test_oversized_fc03_reads_are_flagged_as_dropped(self):
        """A read the machine will not answer must say so in the corpus.

        `modbus_rtu_slave_uart4_esp32` opens its FC03 path with
        `if (0x40 < quantity) return;` -- no exception response, nothing on the
        wire, indistinguishable from a client that never sent the frame
        (5). The vendor app's own slot read asks for 167, so these
        entries are a true record of what goes out and are kept; what they must
        not do is look like frames that work.
        """
        for entry in self.corpus:
            if entry["fc"] != "03":
                continue
            quantity = entry.get("quantity") or 0
            with self.subTest(name=entry["name"], quantity=quantity):
                if quantity > FC03_MAX_QUANTITY:
                    self.assertTrue(
                        entry.get("firmware_drops_this_frame"),
                        f"{entry['name']} asks for {quantity} registers; the "
                        "STM32 answers at most 64 and drops the rest in "
                        "silence. Chunk it, or mark it "
                        "firmware_drops_this_frame.")
                else:
                    self.assertNotIn("firmware_drops_this_frame", entry)

    def test_the_chunked_slot_read_covers_the_whole_slot(self):
        """The three slot-1 chunks must tile 2048-2214 with no gap or overlap."""
        chunks = sorted(
            (e["address"], e["quantity"]) for e in self.corpus
            if e["name"].startswith("read_curve_segment_1_part_"))
        self.assertEqual(len(chunks), 3)
        cursor = 2048
        for address, quantity in chunks:
            self.assertEqual(address, cursor)
            cursor += quantity
        self.assertEqual(cursor, 2048 + 167)

    def test_no_conflicting_meanings_for_one_address(self):
        """Same (fc-class, address) must not carry two different meanings.

        Coils and holding registers are separate address spaces, so key on
        the access class rather than the raw function code. On/off or
        read/write variants of one function are fine -- what we forbid is
        one address being documented as two unrelated features.
        """
        space = {"01": "coil", "05": "coil", "03": "reg", "06": "reg", "10": "reg"}
        # feature = the entry name with trailing on/off/length/chunk
        # qualifiers removed, so "read_settings_16" and "read_settings_64" (the
        # same block read at two lengths) collapse to one feature, and so do
        # "read_curve_segment_1" and its "_part_2" chunks -- a slot that has to
        # be read in three frames because of the firmware's 64-register cap
        # is still one feature at one address.
        suffixes = ("_start", "_stop", "_on", "_off", "_arm", "_toggle_on",
                    "_toggle_off", "_part")

        def feature_of(name):
            while True:
                for suf in suffixes:
                    if name.endswith(suf):
                        name = name[: -len(suf)]
                        break
                else:
                    head, sep, tail = name.rpartition("_")
                    if sep and tail.isdigit():
                        name = head
                        continue
                    return name

        by_addr = {}
        for entry in self.corpus:
            if entry["fc"] == "ff55":
                continue
            feature = feature_of(entry["name"])
            key = (space[entry["fc"]], entry["address"])
            by_addr.setdefault(key, set()).add(feature)

        conflicts = {k: v for k, v in by_addr.items() if len(v) > 1}
        # Known-and-accepted overlaps: one register legitimately serves both a
        # read and a distinct write role.
        accepted = {
            ("reg", 1404),  # 0x057C: telemetry block read + reporting-enable write
            ("reg", 356),   # 0x0164: arming write + its readback
        }
        conflicts = {k: v for k, v in conflicts.items() if k not in accepted}
        self.assertEqual(
            conflicts, {},
            f"address(es) documented with conflicting meanings: {conflicts}",
        )


if __name__ == "__main__":
    unittest.main()

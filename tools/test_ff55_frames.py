"""Tests for the FF55 frame family in tools/crc16.py against its vector corpus.

The Swift codec (`ExactExtractCore.FF55`) transcribes the same frames from
`tests/vectors/ff55-frames.json`. Both implementations are pinned to the file,
so neither can drift without this failing.
"""

import json
import os
import unittest

import crc16

REPO_ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
CORPUS_PATH = os.path.join(REPO_ROOT, "tests", "vectors", "ff55-frames.json")

with open(CORPUS_PATH) as handle:
    CORPUS = json.load(handle)

VECTORS = {v["name"]: v for v in CORPUS["vectors"]}


def raw(name):
    return bytes.fromhex(VECTORS[name]["hex"].replace(" ", ""))


class FF55CorpusTests(unittest.TestCase):
    """Every golden frame parses under the documented framing."""

    def test_every_vector_checksums(self):
        for name in VECTORS:
            with self.subTest(frame=name):
                self.assertTrue(crc16.check_ff55_frame(raw(name)))

    def test_every_vector_matches_its_declared_fields(self):
        for name, vector in VECTORS.items():
            with self.subTest(frame=name):
                data = raw(name)
                self.assertEqual(int.from_bytes(data[2:4], "big"), vector["standing"])
                self.assertEqual(data[4], vector["command"])
                self.assertEqual(list(data[7:-1]), vector["payload"])

    def test_length_field_counts_payload_only(self):
        """Not the checksum, and not itself.

        A third-party reading says the length includes the trailing checksum
        byte. The heartbeat disproves it: 20 bytes total, 7 of
        header, a declared length of 12, and one checksum.
        """
        for name, vector in VECTORS.items():
            with self.subTest(frame=name):
                data = raw(name)
                declared = int.from_bytes(data[5:7], "big")
                self.assertEqual(declared, len(vector["payload"]))
                self.assertEqual(len(data), 8 + declared)


class FF55BuilderTests(unittest.TestCase):
    """`crc16.ff55_frame` reproduces the corpus byte for byte."""

    def test_rebuilds_module_frames(self):
        for name in ("get_request_off", "get_request_on", "modbus_activity_ping"):
            with self.subTest(frame=name):
                vector = VECTORS[name]
                built = crc16.ff55_frame(
                    "%02X" % vector["command"],
                    bytes(vector["payload"]).hex(),
                    standing="%04X" % vector["standing"],
                )
                self.assertEqual(bytes.fromhex(built), raw(name))

    def test_rebuilds_accessory_frames(self):
        """The 'other variant' is this builder with a different standing.

        The prior-art review describes `FF55 02 59 20 00 <len> …` as a separate framing
        with a hard-coded six-byte header. It is not: standing 0x0259, command
        0x20 — the grinder push the grinder link-register map named from the vendor app — and the
        same length and checksum rules.
        """
        for name in ("heartbeat_accessory", "grinder_settings_push"):
            with self.subTest(frame=name):
                vector = VECTORS[name]
                built = crc16.ff55_frame(
                    "%02X" % vector["command"],
                    bytes(vector["payload"]).hex(),
                    standing="%04X" % vector["standing"],
                )
                self.assertEqual(bytes.fromhex(built), raw(name))


class FF55ChecksumTests(unittest.TestCase):

    def test_matches_the_sum_plus_one_derivation(self):
        """Two independent derivations of the same function.

        Ours sums from the 0x55 onward. A third party derived
        `(sum of the whole frame + 1) mod 256` from live fixtures. They agree
        because 0xFF + 1 is 0 mod 256 — and they agree on frames neither
        project produced.
        """
        for name in VECTORS:
            with self.subTest(frame=name):
                data = raw(name)
                self.assertEqual((sum(data[:-1]) + 1) & 0xFF, data[-1])
                self.assertTrue(crc16.check_ff55_frame(data))

    def test_rejects_a_flipped_bit(self):
        data = bytearray(raw("heartbeat_accessory"))
        data[8] ^= 0x01
        self.assertFalse(crc16.check_ff55_frame(bytes(data)))

    def test_rejects_a_modbus_frame(self):
        # `01 05 00 96 FF 00 6C 16` — start a shot. The one frame that must
        # never be routed to the wrong decoder in either direction.
        self.assertFalse(crc16.check_ff55_frame(bytes.fromhex("01050096FF006C16")))


if __name__ == "__main__":
    unittest.main()

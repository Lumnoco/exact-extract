"""Cross-check the Swift telemetry literals against the JSON they were copied from.

The golden-vector cross-check. `Core/Tests/ExactExtractTransportTests/TestSupport.swift` transcribes
the 0x057C golden frames from `tests/vectors/telemetry-057c.json` as Swift
string/array literals, on purpose (see that file's header comment) rather than
having Swift read the JSON at test time. That is the right call: the literals
*are* the contract, and a silent re-read at test time would hide a real
protocol change instead of failing on it.

But nothing enforced the *transcription itself* being correct. `Package.swift`
declares no test resources, so the Swift test targets cannot open the JSON at
all, and every other reference to the vector file from Swift is a comment.
Python already loads the JSON (`test_decode_telemetry.py`). This module closes
the loop from the other side: it parses the literals back out of the Swift
source with a regex and asserts they still equal the JSON entries they claim
to be quoting. Edit either file on its own and this fails.

This is deliberately independent of `decode_telemetry.py` — it does not care
whether the *decoder* is correct, only whether the two copies of the raw
frames still agree byte for byte.
"""

from __future__ import annotations

import json
import os
import re
import sys
import unittest

REPO_ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
SWIFT_PATH = os.path.join(
    REPO_ROOT,
    "Core",
    "Tests",
    "ExactExtractTransportTests",
    "TestSupport.swift",
)
VECTORS_PATH = os.path.join(REPO_ROOT, "tests", "vectors", "telemetry-057c.json")

# Matches `static let <name>[: [UInt16]] = <rhs>`, where <rhs> runs up to the
# next `static let` declaration (skipping any doc comments immediately in
# front of it) or the end of the searched text. This tolerates the RHS being
# a single quoted hex string, several quoted strings joined with `+` across
# lines (as `response20` and `response20Warning` are), or an `[UInt16]` array
# literal spread over multiple lines.
ASSIGN_RE = re.compile(
    r"static let (?P<name>\w+)\s*(?::\s*\[UInt16\]\s*)?=\s*"
    r"(?P<rhs>.*?)(?=(?:\n\s*(?:///.*\n)*\s*static let)|\Z)",
    re.DOTALL,
)

STRING_LITERAL_RE = re.compile(r'"([^"]*)"')
INT_LITERAL_RE = re.compile(r"-?\d+")


def _normalize_hex(value: str) -> str:
    """Upper-case and strip everything but hex digits, so case/whitespace/
    separators never cause a false mismatch — only the digits matter."""
    return re.sub(r"[^0-9A-Fa-f]", "", value).upper()


def extract_swift_literals(source: str) -> dict[str, object]:
    """Parse `enum TelemetryVectors` in TestSupport.swift.

    Returns a dict mapping each `static let` identifier to either a
    normalized hex string (for quoted-string RHS, concatenation included) or
    a list of ints (for an `[UInt16]` array RHS).
    """
    enum_match = re.search(r"enum TelemetryVectors\s*\{(.*)\n\}", source, re.DOTALL)
    if not enum_match:
        return {}
    body = enum_match.group(1)

    literals: dict[str, object] = {}
    for match in ASSIGN_RE.finditer(body):
        name = match.group("name")
        rhs = match.group("rhs").strip()

        string_pieces = STRING_LITERAL_RE.findall(rhs)
        if string_pieces:
            # One or more quoted hex chunks, possibly `+`-concatenated.
            literals[name] = _normalize_hex("".join(string_pieces))
        elif rhs.startswith("["):
            literals[name] = [int(n) for n in INT_LITERAL_RE.findall(rhs)]
    return literals


def _vector(vector_map: dict, name: str) -> dict:
    for vector in vector_map["vectors"]:
        if vector["name"] == name:
            return vector
    raise KeyError(f"no vector named {name!r} in {VECTORS_PATH}")


# (Swift identifier, JSON path description, accessor) — the correspondence is
# the one documented in TestSupport.swift's own comments (lines above each
# `static let`), transcribed here as executable checks rather than prose.
def _mapping(vector_map: dict) -> list[tuple[str, object]]:
    return [
        ("request20", _normalize_hex(vector_map["block"]["request_frames"]["20"])),
        ("request22", _normalize_hex(vector_map["block"]["request_frames"]["22"])),
        ("detectionLatchWrite", _normalize_hex(vector_map["block"]["enable_reporting_frame"])),
        ("nominalRegisters", _vector(vector_map, "qty22_nominal")["raw_registers"]),
        ("response22", _normalize_hex(_vector(vector_map, "qty22_nominal")["frame"])),
        ("response20", _normalize_hex(_vector(vector_map, "qty20_nominal")["frame"])),
        (
            "response20Warning",
            _normalize_hex(_vector(vector_map, "qty20_cleaning_with_warning")["frame"]),
        ),
    ]


# A floor on how many literals must be found and compared. If TestSupport.swift
# is restructured so the regex above stops matching anything, every check
# would otherwise be vacuously skipped and this suite would report a hollow
# green. Asserting a minimum count turns "parsed nothing" into a failure
# instead of a silent pass -- exactly the failure mode this file exists to
# rule out.
MINIMUM_EXPECTED_COMPARISONS = 5


class GoldenVectorParityTest(unittest.TestCase):
    """The Swift literals must still match the JSON they were copied from."""

    @classmethod
    def setUpClass(cls):
        with open(SWIFT_PATH, encoding="utf-8") as handle:
            cls.swift_source = handle.read()
        with open(VECTORS_PATH, encoding="utf-8") as handle:
            cls.vector_map = json.load(handle)
        cls.swift_literals = extract_swift_literals(cls.swift_source)

    def test_parsing_found_the_expected_literals(self):
        # Guards the whole module: if this fails, every comparison below was
        # skipped for lack of data, and that must not read as success.
        self.assertGreaterEqual(
            len(self.swift_literals),
            MINIMUM_EXPECTED_COMPARISONS,
            "Parsed %d literal(s) out of TestSupport.swift (%s); expected at "
            "least %d. Either the enum is empty, or the regex in "
            "test_golden_vector_parity.py no longer matches its shape -- "
            "update the parser, don't ignore this."
            % (len(self.swift_literals), SWIFT_PATH, MINIMUM_EXPECTED_COMPARISONS),
        )

    def test_swift_literals_match_json_vectors(self):
        mapping = _mapping(self.vector_map)
        self.assertGreaterEqual(
            len(mapping),
            MINIMUM_EXPECTED_COMPARISONS,
            "The mapping table itself is short -- fix the test, not the data.",
        )
        missing = [name for name, _ in mapping if name not in self.swift_literals]
        self.assertFalse(
            missing,
            "TestSupport.swift no longer declares: %s. Update "
            "test_golden_vector_parity.py's parser or mapping if the enum "
            "was intentionally restructured." % ", ".join(missing),
        )
        for name, expected in mapping:
            with self.subTest(literal=name):
                self.assertEqual(
                    self.swift_literals[name],
                    expected,
                    "Core/Tests/ExactExtractTransportTests/TestSupport.swift's "
                    "`%s` no longer matches tests/vectors/telemetry-057c.json. "
                    "One of the two was edited without the other -- decide "
                    "which is right and fix it there; do not paper over this "
                    "by editing the test." % name,
                )


if __name__ == "__main__":
    unittest.main()


# ---------------------------------------------------------------------------
# Curve codec
# ---------------------------------------------------------------------------
#
# `Core/Tests/ExactExtractCoreTests/BrewCurveTests.swift` has exactly the same
# arrangement, and until the curve-test pinning fix it carried exactly the same false claim: that
# transcribing `tests/vectors/curve-encoding.json` as Swift literals pins the
# two implementations to each other. It does not, for the same reason — Swift
# cannot read the JSON — so the transcription was unchecked in both directions.
#
# What is compared here is the register-level write plan (`ops`), not the
# recipe model. That is deliberate: `ops` is what actually goes on the wire to
# a machine with a heated boiler, and it is the layer where a transcription
# slip would be both silent and expensive.

CURVE_SWIFT_PATH = os.path.join(
    REPO_ROOT,
    "Core",
    "Tests",
    "ExactExtractCoreTests",
    "BrewCurveTests.swift",
)
CURVE_VECTORS_PATH = os.path.join(REPO_ROOT, "tests", "vectors", "curve-encoding.json")

# `.writeRegisters(address: 2048, declaredQuantity: 7, registers: [1, 1, ...])`
WRITE_REGISTERS_RE = re.compile(
    r"\.writeRegisters\(\s*address:\s*(?P<address>\d+)\s*,\s*"
    r"declaredQuantity:\s*(?P<quantity>\d+)\s*,\s*"
    r"registers:\s*\[(?P<registers>[^\]]*)\]\s*\)",
    re.DOTALL,
)
# `.writeRegister(address: 87, value: 2)` — singular, a different op.
WRITE_REGISTER_RE = re.compile(
    r"\.writeRegister\(\s*address:\s*(?P<address>\d+)\s*,\s*value:\s*(?P<value>\d+)\s*\)"
)

# One per worked example in the JSON. If a name here stops existing in the
# Swift file the count assertion below fails, which is the point.
# `examples[3]` is deliberately absent. It is the free curve, and the vector
# file describes it with `expected_block_addresses` / `expected_trailer` rather
# than an `ops` array, because a free curve is eight column blocks rather than a
# stage list. BrewCurveTests pins it through those fields instead. Cross-checking
# it needs a second comparator, which is worth doing but is not this function --
# and saying so here is better than quietly implying four examples are covered
# when three are.
CURVE_OPS_BINDINGS = {
    "twoStageOps": 0,
    "flowPriorityOps": 1,
    "modeTwoOps": 2,
}

MINIMUM_EXPECTED_CURVE_OPS = 8


def _swift_ops_blocks(source: str) -> dict[str, str]:
    """Slice out each `static let <name>Ops: [CurveWriteOperation] = [ ... ]`."""
    blocks: dict[str, str] = {}
    pattern = re.compile(
        r"static let (?P<name>\w+Ops)\s*:\s*\[CurveWriteOperation\]\s*=\s*\[",
    )
    for match in pattern.finditer(source):
        start = match.end()
        depth = 1
        index = start
        while index < len(source) and depth > 0:
            if source[index] == "[":
                depth += 1
            elif source[index] == "]":
                depth -= 1
            index += 1
        blocks[match.group("name")] = source[start : index - 1]
    return blocks


def _parse_swift_ops(block: str) -> list[dict]:
    """Parse one Swift ops literal into the JSON `ops` shape, in source order."""
    ops: list[dict] = []
    for match in sorted(
        list(WRITE_REGISTERS_RE.finditer(block)) + list(WRITE_REGISTER_RE.finditer(block)),
        key=lambda m: m.start(),
    ):
        groups = match.groupdict()
        if "registers" in groups:
            registers = [
                int(value.strip())
                for value in groups["registers"].split(",")
                if value.strip()
            ]
            ops.append(
                {
                    "address": int(groups["address"]),
                    "quantity": int(groups["quantity"]),
                    "registers": registers,
                }
            )
        else:
            # A single-register write is FC06 in the JSON, carrying `value`.
            ops.append({"address": int(groups["address"]), "value": int(groups["value"])})
    return ops


def _json_ops(example: dict) -> list[dict]:
    ops: list[dict] = []
    for op in example["ops"]:
        if "registers" in op:
            ops.append(
                {
                    "address": op["address"],
                    "quantity": op["quantity"],
                    "registers": list(op["registers"]),
                }
            )
        else:
            ops.append({"address": op["address"], "value": op["value"]})
    return ops


class CurveVectorParityTests(unittest.TestCase):
    """the curve-test pinning fix: the curve literals must still equal the JSON they quote."""

    @classmethod
    def setUpClass(cls) -> None:
        with open(CURVE_SWIFT_PATH, "r", encoding="utf-8") as handle:
            cls.source = handle.read()
        with open(CURVE_VECTORS_PATH, "r", encoding="utf-8") as handle:
            cls.vectors = json.load(handle)
        cls.blocks = _swift_ops_blocks(cls.source)

    def test_parser_found_the_literals(self) -> None:
        """A parser that matches nothing must fail, not pass vacuously.

        This is the failure mode that makes a cross-check worthless: rename or
        reformat the Swift declarations, match zero of them, and every
        comparison below trivially succeeds while the drift it exists to catch
        goes straight through.
        """
        total = sum(len(_parse_swift_ops(block)) for block in self.blocks.values())
        self.assertGreaterEqual(
            total,
            MINIMUM_EXPECTED_CURVE_OPS,
            "parsed only %d curve ops out of %s -- the regex has probably stopped "
            "matching BrewCurveTests.swift. Fix the parser; do not lower this bound."
            % (total, CURVE_SWIFT_PATH),
        )

    def test_every_binding_exists(self) -> None:
        for name in CURVE_OPS_BINDINGS:
            self.assertIn(
                name,
                self.blocks,
                "%s no longer declares `%s` -- if it was renamed, update "
                "CURVE_OPS_BINDINGS so the cross-check keeps covering it."
                % (CURVE_SWIFT_PATH, name),
            )

    def test_ops_match_the_vector_file(self) -> None:
        for name, index in CURVE_OPS_BINDINGS.items():
            if name not in self.blocks:
                continue  # reported by test_every_binding_exists
            with self.subTest(example=name):
                expected = _json_ops(self.vectors["examples"][index])
                actual = _parse_swift_ops(self.blocks[name])
                self.assertEqual(
                    actual,
                    expected,
                    "%s's `%s` no longer matches examples[%d] in %s. One of the two "
                    "was edited without the other -- decide which is right and fix "
                    "it there; do not paper over this by editing the test."
                    % (CURVE_SWIFT_PATH, name, index, CURVE_VECTORS_PATH),
                )


CAPTURED_SWIFT_PATH = os.path.join(
    REPO_ROOT,
    "Core",
    "Tests",
    "ExactExtractCoreTests",
    "CapturedUploadTests.swift",
)

# one per `captured_uploads.uploads[i]`, in file order.
CAPTURED_OPS_BINDINGS = {
    "weight5gOps": 0,
    "volume5mlOps": 1,
    "weight30gOps": 2,
    "volume30mlOps": 3,
    "weight18gOps": 4,
    "volume18mlOps": 5,
}


class CapturedUploadParityTests(unittest.TestCase):
    """the curve-upload work: the captured-upload literals must still equal the JSON they quote."""

    @classmethod
    def setUpClass(cls) -> None:
        with open(CAPTURED_SWIFT_PATH, "r", encoding="utf-8") as handle:
            cls.blocks = _swift_ops_blocks(handle.read())
        with open(CURVE_VECTORS_PATH, "r", encoding="utf-8") as handle:
            cls.uploads = json.load(handle)["captured_uploads"]["uploads"]

    def test_every_upload_has_a_binding(self) -> None:
        self.assertEqual(sorted(CAPTURED_OPS_BINDINGS.values()), list(range(len(self.uploads))))

    def test_ops_match_the_vector_file(self) -> None:
        for name, index in CAPTURED_OPS_BINDINGS.items():
            with self.subTest(upload=name):
                self.assertIn(name, self.blocks, "%s no longer declares `%s`" % (CAPTURED_SWIFT_PATH, name))
                self.assertEqual(
                    _parse_swift_ops(self.blocks[name]),
                    _json_ops(self.uploads[index]),
                    "%s's `%s` no longer matches captured_uploads.uploads[%d]. Decide "
                    "which is right and fix it there." % (CAPTURED_SWIFT_PATH, name, index),
                )


class ReadBackVectorParityTests(unittest.TestCase):
    """the read-back curve validation: the read-back vector is hardware truth; both sides must hold it.

    This is the one curve vector that did not come from reading the vendor's
    source -- it was read off the owner's machine, and its three pressure
    plateaus were then measured coming out of that machine. Which makes an
    unnoticed divergence between the two implementations more expensive here
    than anywhere else in this file: there is no source to go back and re-read,
    only a capture, and the machine is not always on the bench.
    """

    @classmethod
    def setUpClass(cls) -> None:
        with open(CURVE_SWIFT_PATH, "r", encoding="utf-8") as handle:
            cls.source = handle.read()
        with open(CURVE_VECTORS_PATH, "r", encoding="utf-8") as handle:
            cls.vectors = json.load(handle)
        cls.blocks = _swift_ops_blocks(cls.source)
        cls.example = cls.vectors["read_back"]["examples"][0]

    def test_swift_declares_the_read_back_ops(self) -> None:
        self.assertIn(
            "slotTwoReadBackOps",
            self.blocks,
            "%s no longer declares `slotTwoReadBackOps` -- the hardware vector has "
            "lost its cross-check." % CURVE_SWIFT_PATH,
        )

    def test_read_back_ops_match_the_vector_file(self) -> None:
        actual = _parse_swift_ops(self.blocks["slotTwoReadBackOps"])
        self.assertEqual(
            actual,
            _json_ops(dict(ops=self.example["expected_ops"])),
            "%s's `slotTwoReadBackOps` no longer matches read_back.examples[0] in "
            "%s. These registers were read off a real machine -- neither side may "
            "be 'corrected' to match the other without re-reading the capture at "
            "the Run 09a register-sweep capture."
            % (CURVE_SWIFT_PATH, CURVE_VECTORS_PATH),
        )

    def test_python_decodes_the_vector_to_its_expected_curve(self) -> None:
        """The Python side of the same vector, end to end."""
        sys.path.insert(0, os.path.join(REPO_ROOT, "tools"))
        import curve_codec  # noqa: E402

        layout = curve_codec.load_layout()
        self.assertEqual(
            curve_codec.decode_slot_from_block(
                self.example["registers"], self.example["key_num"], layout
            ),
            self.example["expected_curve"],
        )

    def test_both_sides_agree_on_the_measured_plateaus(self) -> None:
        """1.0 / 8.0 / 6.0 bar — the numbers the machine itself produced.

        Asserted against the Swift source text rather than the parsed ops,
        because this is the claim a reader of either file is most likely to
        trust without checking: that these three registers are what the hardware
        ran.
        """
        bars = [stage["bar"] for stage in self.example["expected_curve"]["data"]]
        self.assertEqual(bars, [1.0, 8.0, 6.0])
        self.assertIn(
            "#expect(recipe.stages.map(\\.bar) == [1.0, 8.0, 6.0])",
            self.source,
            "the Swift suite no longer asserts the measured pressure plateaus.",
        )

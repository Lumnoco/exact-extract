"""Tests for tools/open_questions.py and tools/normalize_confidence.py."""

import json
import pathlib
import unittest

from tools import normalize_confidence as nc
from tools import open_questions as oq

VECTORS = pathlib.Path("tests/vectors")


class ConfidenceNormalisation(unittest.TestCase):
    """The judgement calls encoded in the migration, pinned."""

    def test_high_reads_as_confirmed(self):
        # Every use of "high" in this corpus cites a line of the vendor's own
        # code. That is the same standing as "confirmed"; two words for one
        # idea is how the vocabulary drifted in the first place.
        self.assertEqual(nc.classify("high"), ("confirmed", None))

    def test_a_compound_claim_keeps_its_weakest_aspect(self):
        # "confirmed (cmd) / guess (payload)" is two claims. The honest single
        # confidence is the lower one: a certain command byte does not make the
        # payload less of a guess, and the payload is what needs testing.
        level, note = nc.classify("confirmed (cmd) / guess (payload)")
        self.assertEqual(level, "guess")
        self.assertIn("payload", note)

    def test_prose_is_preserved_not_discarded(self):
        level, note = nc.classify("high (field), medium (s vs 0.1 s)")
        self.assertEqual(level, "possible")
        self.assertEqual(note, "high (field), medium (s vs 0.1 s)")

    def test_medium_high_beats_medium_in_prose(self):
        # Longest-first matching, or "medium-high" would be read as "medium".
        self.assertEqual(nc.classify("medium-high")[0], "likely")

    def test_an_unrecognised_string_is_a_guess_not_a_crash(self):
        level, note = nc.classify("who knows honestly")
        self.assertEqual(level, "guess")
        self.assertEqual(note, "who knows honestly")

    def test_weakest_picks_the_least_certain(self):
        self.assertEqual(nc.weakest(["confirmed", "guess", "likely"]), "guess")


class Corpus(unittest.TestCase):
    """Invariants over the real vector files."""

    def setUp(self):
        self.claims = list(oq.claims())

    def test_every_claim_carries_both_axes(self):
        # The whole point of the open-questions manifest: how sure we are, and how we know, are
        # different questions and both must be answerable for every claim.
        for claim in self.claims:
            self.assertIn(claim["confidence"], oq.UNCERTAINTY, claim["name"])
            self.assertIn(
                claim["evidence_source"],
                {"our-live-capture", "our-firmware-re", "our-static-analysis",
         "third-party-live", "inference"},
                claim["name"])

    def test_the_vocabulary_is_closed(self):
        # A regression guard: if someone adds a claim with a freeform
        # confidence, the ranking silently treats it as a guess. Catch it here
        # instead.
        for path in VECTORS.glob("*.json"):
            data = json.loads(path.read_text())

            def walk(node):
                if isinstance(node, dict):
                    if "confidence" in node:
                        self.assertIn(
                            node["confidence"], oq.UNCERTAINTY,
                            f"{path.name}: {node['confidence']!r} is not in the closed set")
                    for value in node.values():
                        walk(value)
                elif isinstance(node, list):
                    for value in node:
                        walk(value)

            walk(data)

    def test_nothing_is_settled_yet(self):
        # Not an aspiration — a fact, and the single most important thing the
        # manifest says. Every claim rests on reading the vendor app; none has
        # been checked against our machine. When the hardware capture sessions happens this test
        # starts failing, and that failure is the good news.
        settled = [c for c in self.claims if c["settled"]]
        self.assertEqual(
            settled, [],
            "Something is now settled by our own capture — update this test, it is "
            "recording the pre-hardware state on purpose.")

    def test_static_analysis_confirmation_does_not_count_as_settled(self):
        # The trap the telemetry-semantics work caught: `confirmed` from static analysis is
        # confidence about the *app*, and the app is not the machine.
        confirmed_statically = [
            c for c in self.claims
            if c["confidence"] == "confirmed" and c["evidence_source"] == "our-static-analysis"
        ]
        self.assertTrue(confirmed_statically)
        self.assertTrue(all(not c["settled"] for c in confirmed_statically))

    def test_actuating_claims_are_floored_at_the_top_impact_band(self):
        # Being wrong about a coil that moves water is not the same class of
        # wrong as being wrong about a display field, whatever file it is in.
        for claim in self.claims:
            if claim["actuating"]:
                self.assertGreaterEqual(
                    claim["risk"], 4 * oq.UNCERTAINTY[claim["confidence"]], claim["name"])

    def test_every_claim_maps_to_a_run(self):
        # An unmapped claim is one the session would not know to test.
        for claim in self.claims:
            self.assertNotEqual(claim["run"], "--", f"{claim['file']} has no runsheet run")

    def test_unread_registers_are_identified_individually(self):
        # An unread register used to have `field: null` by definition, so the
        # name fallback had to reach for the index or it would print the
        # container name seven times and hide exactly the rows the telemetry-semantics work says to
        # look at.
        #
        # ⚠️ That "by definition" stopped being true in the shot state-machine review. Registers 9 and
        # 10 are **named fields the app does not read** — the volume and weight
        # brew targets, decoded off the firmware. `app_reads: false` is a fact
        # about the vendor app; it never implied we knew nothing about the
        # register, and now two of them prove it.
        #
        # So the invariant is not "unread implies index-named". It is that every
        # unread register is identifiable as *itself*.
        unread = [c for c in self.claims if c["app_reads"] is False]
        self.assertTrue(unread)
        for claim in unread:
            self.assertNotIn(claim["name"], ("registers", "fields", "?"),
                             "fell through to the container name")
        self.assertEqual(len({c["name"] for c in unread}), len(unread),
                         "two unread registers share a name, so one is hiding")

    def test_a_named_field_can_still_be_one_the_app_never_reads(self):
        """The telemetry-semantics work shape, now present in the corpus rather than hypothetical."""
        named_but_unread = [c for c in self.claims
                            if c["app_reads"] is False
                            and not c["name"].startswith("register ")]
        self.assertTrue(
            named_but_unread,
            "the shot state-machine review named registers 9 and 10 while leaving app_reads false; if "
            "this is empty, either that was undone or app_reads was quietly "
            "flipped to match the name")

    def test_the_flow_unit_is_the_single_riskiest_open_question(self):
        # `tflowUnit` is a guess in the highest-impact file, and it decides
        # whether the machine's flow is mL/s or g/s — the question the flow-unit label fix
        # surfaced in the UI. If the ranking ever stops putting it at the top,
        # the weights have drifted.
        ranked = sorted(self.claims, key=lambda c: -c["risk"])
        self.assertEqual(ranked[0]["name"], "tflowUnit")


if __name__ == "__main__":
    unittest.main()

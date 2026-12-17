#!/usr/bin/env python3
"""Tests for the DashboardModel size guard."""

import io
import pathlib
import sys
import tempfile
import unittest

sys.path.insert(0, str(pathlib.Path(__file__).resolve().parent.parent))

from tools import check_model_size as guard  # noqa: E402


def write(body):
    path = pathlib.Path(tempfile.mkdtemp()) / "Model.swift"
    path.write_text(body)
    return path


class Measurement(unittest.TestCase):
    """The distinction the whole issue turned on."""

    def test_doc_comments_are_not_counted_as_code(self):
        # ⚠️ This is the bug in the original 1606 LOC figure. A file that is
        # mostly prose is not a God object, and counting the two together made
        # a 620-line view model look like one.
        path = write("\n".join([
            "/// one", "/// two", "/// three",
            "    var a: Int = 0",
        ]))
        code, doc, _, _, _ = guard.measure(path)
        self.assertEqual(doc, 3)
        self.assertEqual(code, 1)

    def test_ordinary_comments_and_blanks_are_not_code_either(self):
        path = write("// a note\n\n    var a: Int = 0\n")
        code, _, comment, blank, _ = guard.measure(path)
        self.assertEqual((code, comment, blank), (1, 1, 1))

    def test_a_computed_property_is_not_a_stored_one(self):
        # The ceiling is about state the model owns. A computed property that
        # forwards to a collaborator is the *result* of the decomposition, and
        # counting it would penalise exactly the shape we want.
        path = write("\n".join([
            "    var stored: Int = 0",
            "    private(set) var alsoStored: String = \"\"",
            "    var computed: Int { stored + 1 }",
            "    var forwarded: Bool { coordinator?.thing ?? false }",
        ]))
        _, _, _, _, stored = guard.measure(path)
        self.assertEqual(stored, 2)


class Ceilings(unittest.TestCase):

    def test_the_real_model_is_under_its_ceilings(self):
        self.assertEqual(guard.check(out=io.StringIO()), [])

    def test_too_much_code_fails(self):
        path = write("\n".join(f"    doSomething({i})" for i in range(guard.MAX_CODE_LINES + 1)))
        failures = guard.check(path, out=io.StringIO())
        self.assertTrue(any("code lines exceeds" in f for f in failures), failures)

    def test_too_many_stored_properties_fails(self):
        path = write("\n".join(
            f"    var p{i}: Int = 0" for i in range(guard.MAX_STORED_PROPERTIES + 1)))
        failures = guard.check(path, out=io.StringIO())
        self.assertTrue(any("stored properties exceeds" in f for f in failures), failures)

    def test_a_missing_collaborator_fails(self):
        # The case a line count alone would miss: the model absorbs a
        # collaborator's job while some other section happens to shrink.
        original = guard.REQUIRED_COLLABORATORS
        guard.REQUIRED_COLLABORATORS = original + ("App/ExactExtract/NotAThing.swift",)
        try:
            failures = guard.check(out=io.StringIO())
            self.assertTrue(any("NotAThing" in f for f in failures), failures)
        finally:
            guard.REQUIRED_COLLABORATORS = original

    def test_the_ceilings_leave_headroom_but_not_a_lot(self):
        # A ceiling far above the measurement is not a guard, it is a comment.
        code, _, _, _, stored = guard.measure()
        self.assertLess(guard.MAX_CODE_LINES - code, 150)
        self.assertLess(guard.MAX_STORED_PROPERTIES - stored, 15)


if __name__ == "__main__":
    unittest.main()

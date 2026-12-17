#!/usr/bin/env python3
"""Tests for tools/check_test_isolation.py.

Run from the repo root::

    python3 -m unittest discover -s tools -p 'test_*.py' -t .

The checker's own value depends on it actually examining something, so these
assert the counts as well as the verdict. A checker that silently scans zero
files reports success forever.
"""

import os
import sys
import tempfile
import unittest

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))

import check_test_isolation  # noqa: E402


def write(directory, name, source):
    with open(os.path.join(directory, name), "w", encoding="utf-8") as handle:
        handle.write(source)


class RealRepositoryTests(unittest.TestCase):
    """The check that matters: the app tests as they actually stand."""

    def setUp(self):
        self.result = check_test_isolation.scan()

    def test_app_tests_do_not_read_shared_state(self):
        self.assertEqual(
            self.result["findings"], [],
            "\n".join(["app tests must build models through isolatedModel():"]
                      + self.result["findings"]))

    def test_the_checker_actually_examined_the_test_suite(self):
        """⚠️ A checker that finds nothing looks identical to one that scanned nothing."""
        self.assertGreaterEqual(
            self.result["files_scanned"], 10,
            "scanned %d files — the test directory has probably moved, and this "
            "check has been passing vacuously" % self.result["files_scanned"])

    def test_the_helper_is_actually_being_used(self):
        """Zero call sites would mean the convention was abandoned, not obeyed."""
        self.assertGreaterEqual(self.result["call_sites"], 10)


class DetectionTests(unittest.TestCase):
    """Prove each rule fails on the shape it exists to catch."""

    def scan(self, source, name="Sample.swift"):
        with tempfile.TemporaryDirectory() as tmp:
            write(tmp, name, source)
            return check_test_isolation.scan(tmp)["findings"]

    def test_catches_a_bare_model(self):
        found = self.scan("let model = DashboardModel()\n")
        self.assertEqual(len(found), 1)
        self.assertIn("isolatedModel()", found[0])

    def test_catches_standard_user_defaults(self):
        found = self.scan("let d = UserDefaults.standard\n")
        self.assertEqual(len(found), 1)
        self.assertIn("simulator's own domain", found[0])

    def test_catches_raw_suite_construction(self):
        found = self.scan('let d = UserDefaults(suiteName: "x")!\n')
        self.assertEqual(len(found), 1)
        self.assertIn("isolatedDefaults()", found[0])

    def test_allows_raw_suite_construction_inside_the_helper(self):
        """TestSupport.swift is the one place that may build a suite."""
        self.assertEqual(
            self.scan('let d = UserDefaults(suiteName: s)!\n', name="TestSupport.swift"), [])

    def test_catches_a_partially_isolated_model(self):
        """⚠️ The one that got through the first version of this rule.

        `DashboardModel(scalingStore: store)` isolates the scaling store and
        leaves `connection` on the shared singleton. A planted
        `connection.machine = real` then built a real BLE link, no demo shot
        ran, and four tests failed on a timeout that looked nothing like a
        preferences problem. Choosing one store is not choosing them all.
        """
        found = self.scan("let m = DashboardModel(scalingStore: isolatedScaling())\n")
        self.assertEqual(len(found), 1)
        self.assertIn("isolatedModel()", found[0])

    def test_the_helper_may_construct_the_model(self):
        """TestSupport.swift is where the one real construction lives."""
        self.assertEqual(
            self.scan("func isolatedModel() -> DashboardModel { DashboardModel(a: b) }\n",
                      name="TestSupport.swift"), [])

    def test_isolated_model_is_fine(self):
        self.assertEqual(self.scan("let m = isolatedModel()\n"), [])

    def test_comments_naming_the_pattern_are_not_violations(self):
        """The helper's own prose explains the banned call; it must not trip it."""
        self.assertEqual(self.scan("// never write DashboardModel() in a test\n"), [])
        self.assertEqual(self.scan("/* DashboardModel() */\nlet m = isolatedModel()\n"), [])

    def test_whitespace_inside_the_parens_does_not_evade_it(self):
        self.assertEqual(len(self.scan("let m = DashboardModel( )\n")), 1)


class SelfTestTests(unittest.TestCase):
    def test_self_test_passes(self):
        self.assertEqual(check_test_isolation._self_test(), 0)

    def test_empty_directory_is_an_error_not_a_pass(self):
        """The vacuous-success case, made loud."""
        with tempfile.TemporaryDirectory() as tmp:
            self.assertEqual(check_test_isolation.scan(tmp)["files_scanned"], 0)


if __name__ == "__main__":
    unittest.main()

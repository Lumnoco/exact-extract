"""Tests for the CI baseline checker.

The checker is the thing that catches a suite quietly shrinking, so the cases
that matter here are the ones where the underlying command exits 0 and looks
fine.
"""

import contextlib
import io
import json
import tempfile
import unittest
from pathlib import Path

from tools.check_test_counts import (
    CheckFailed,
    check_app,
    check_python,
    check_swift,
    main,
    parse_swift,
)

# Three passing runs, as `swift test` really prints them.
THREE_RUNS = """
✔ Suite "CRC-16/MODBUS" passed after 0.010 seconds.
✔ Test run with 246 tests in 22 suites passed after 0.608 seconds.
✔ Test run with 177 tests in 20 suites passed after 0.083 seconds.
✔ Test run with 178 tests in 11 suites passed after 0.010 seconds.
"""

PYTHON_OUTPUT = """
............................
----------------------------------------------------------------------
Ran 278 tests in 0.074s

OK
"""


class ParseSwiftTests(unittest.TestCase):
    def test_reads_every_run_not_just_the_last(self):
        # The whole point: the last summary says 178, the truth is 601.
        passed, failed = parse_swift(THREE_RUNS)

        self.assertEqual(passed, [246, 177, 178])
        self.assertEqual(failed, [])

    def test_a_failed_run_is_not_counted_as_a_run_that_happened(self):
        output = (
            '✘ Test run with 246 tests in 22 suites failed after 0.6 seconds.\n'
            '✔ Test run with 177 tests in 20 suites passed after 0.1 seconds.\n'
        )

        passed, failed = parse_swift(output)

        self.assertEqual(passed, [177])
        self.assertEqual(failed, [246])


class CheckSwiftTests(unittest.TestCase):
    def test_accepts_the_expected_shape(self):
        message = check_swift(THREE_RUNS, expected_total=601)

        self.assertIn("601 tests across 3 run(s)", message)

    def test_a_missing_target_fails_because_its_tests_go_missing(self):
        # The failure mode this tool exists for. Two targets still pass, the
        # command exits 0, and an entire target's tests are not running — but
        # the total drops by that target's share, which is what catches it.
        two_runs = "\n".join(THREE_RUNS.splitlines()[:-1])

        with self.assertRaises(CheckFailed) as raised:
            check_swift(two_runs, expected_total=601)

        self.assertIn("dropped", str(raised.exception))
        self.assertIn("Tests have gone missing", str(raised.exception))

    def test_one_merged_run_is_accepted_when_the_total_is_right(self):
        # The CI runner's toolchain merges the per-target runs into one
        # summary. Requiring a fixed number of summaries failed a green suite
        # on every CI run until this was fixed — the count is a property of the
        # Swift version, not of the code under test.
        merged = "✔ Test run with 601 tests in 53 suites passed after 0.6 seconds.\n"

        message = check_swift(merged, expected_total=601)

        self.assertIn("601 tests across 1 run(s)", message)

    def test_a_dropped_count_fails_and_says_so(self):
        output = THREE_RUNS.replace("178 tests", "170 tests")

        with self.assertRaises(CheckFailed) as raised:
            check_swift(output, expected_total=601)

        self.assertIn("dropped", str(raised.exception))
        self.assertIn("Tests have gone missing", str(raised.exception))

    def test_growth_fails_too_and_names_the_number_to_write(self):
        # Growth is not an error in itself, but a baseline that moves without
        # anyone saying so stops being a baseline.
        output = THREE_RUNS.replace("178 tests", "182 tests")

        with self.assertRaises(CheckFailed) as raised:
            check_swift(output, expected_total=601)

        self.assertIn("grew", str(raised.exception))
        self.assertIn("605", str(raised.exception))

    def test_a_failing_run_fails_the_check(self):
        output = THREE_RUNS.replace(
            "✔ Test run with 246 tests in 22 suites passed",
            "✘ Test run with 246 tests in 22 suites failed",
        )

        with self.assertRaises(CheckFailed) as raised:
            check_swift(output, expected_total=601)

        self.assertIn("failed", str(raised.exception))

    def test_truncated_output_is_named_as_the_likely_cause(self):
        with self.assertRaises(CheckFailed) as raised:
            check_swift("Building for debugging...\n", expected_total=601)

        self.assertIn("tail", str(raised.exception))


# The app target is one bundle, not three (Core's transport/store/core), so a
# real `xcodebuild test` run prints a single summary line for it.
APP_RUN = '✔ Test run with 86 tests in 24 suites passed after 32.5 seconds.\n'

# The bug the app test-count guard exists for, verbatim: an `-only-testing:` identifier that
# matches nothing. `xcodebuild test` still exits 0.
APP_ZERO_TESTS = (
    "Test Suite 'ExactExtractTests.xctest' passed\n"
    "     Executed 0 tests, with 0 failures\n"
    "Test run with 0 tests in 1 suite passed after 0.002 seconds\n"
)


class CheckAppTests(unittest.TestCase):
    def test_accepts_the_expected_shape(self):
        message = check_app(APP_RUN, expected_total=86)

        self.assertIn("App: 86 tests across 1 run(s)", message)

    def test_a_dropped_count_fails_and_says_so(self):
        output = APP_RUN.replace("86 tests", "80 tests")

        with self.assertRaises(CheckFailed) as raised:
            check_app(output, expected_total=86)

        self.assertIn("dropped", str(raised.exception))
        self.assertIn("only-testing", str(raised.exception))

    def test_zero_tests_is_rejected_not_treated_as_a_pass(self):
        # The exact shape of the demonstrated failure: a filter matching
        # nothing prints this and exits 0. It must not be read as a pass.
        with self.assertRaises(CheckFailed) as raised:
            check_app(APP_ZERO_TESTS, expected_total=86)

        self.assertIn("dropped", str(raised.exception))
        self.assertIn("0", str(raised.exception))

    def test_a_failing_run_fails_the_check(self):
        output = APP_RUN.replace(
            "✔ Test run with 86 tests in 24 suites passed",
            "✘ Test run with 86 tests in 24 suites failed",
        )

        with self.assertRaises(CheckFailed) as raised:
            check_app(output, expected_total=86)

        self.assertIn("failed", str(raised.exception))

    def test_growth_fails_too_and_names_the_number_to_write(self):
        output = APP_RUN.replace("86 tests", "87 tests")

        with self.assertRaises(CheckFailed) as raised:
            check_app(output, expected_total=86)

        self.assertIn("grew", str(raised.exception))
        self.assertIn("87", str(raised.exception))


class CheckPythonTests(unittest.TestCase):
    def test_accepts_a_passing_run(self):
        self.assertIn("278", check_python(PYTHON_OUTPUT, expected_total=278))

    def test_a_failing_run_is_rejected_even_at_the_right_count(self):
        output = PYTHON_OUTPUT.replace("OK", "FAILED (failures=1)")

        with self.assertRaises(CheckFailed):
            check_python(output, expected_total=278)

    def test_the_wrong_working_directory_is_named(self):
        # Running the suite from Core/ produces this, and the message is not
        # obviously about the working directory.
        output = "ImportError: Start directory is not importable"

        with self.assertRaises(CheckFailed) as raised:
            check_python(output, expected_total=278)

        self.assertIn("repository root", str(raised.exception))


class BaselineFileTests(unittest.TestCase):
    def test_the_checked_in_baseline_is_well_formed(self):
        # A malformed baseline would fail every CI run with a JSON error rather
        # than a useful message, so it is worth one test.
        baseline = json.loads(
            (Path(__file__).parent / "test-baseline.json").read_text()
        )

        self.assertIsInstance(baseline["swift"]["total_tests"], int)
        self.assertIsInstance(baseline["python"]["total_tests"], int)
        self.assertIsInstance(baseline["app"]["total_tests"], int)

    def test_the_baseline_does_not_record_a_run_count(self):
        # Guards against reintroducing it. The number of run summaries is a
        # property of the Swift toolchain, not of this repository, and
        # asserting it failed a green suite on every CI run.
        baseline = json.loads(
            (Path(__file__).parent / "test-baseline.json").read_text()
        )

        self.assertNotIn("test_runs", baseline["swift"])


class MainTests(unittest.TestCase):
    def test_exits_nonzero_and_says_FAIL_on_a_shrunken_suite(self):
        with tempfile.TemporaryDirectory() as directory:
            swift = Path(directory) / "swift.txt"
            swift.write_text(THREE_RUNS.replace("178 tests", "1 tests"))
            baseline = Path(directory) / "baseline.json"
            baseline.write_text(
                json.dumps(
                    {
                        "swift": {"total_tests": 601},
                        "python": {"total_tests": 278},
                    }
                )
            )

            with contextlib.redirect_stderr(io.StringIO()) as captured:
                code = main(["--swift", str(swift), "--baseline", str(baseline)])

        self.assertEqual(code, 1)
        self.assertIn("FAIL:", captured.getvalue())

    def test_exits_zero_when_both_suites_match(self):
        with tempfile.TemporaryDirectory() as directory:
            swift = Path(directory) / "swift.txt"
            swift.write_text(THREE_RUNS)
            python = Path(directory) / "python.txt"
            python.write_text(PYTHON_OUTPUT)
            baseline = Path(directory) / "baseline.json"
            baseline.write_text(
                json.dumps(
                    {
                        "swift": {"total_tests": 601},
                        "python": {"total_tests": 278},
                    }
                )
            )

            with contextlib.redirect_stdout(io.StringIO()) as captured:
                code = main(
                    [
                        "--swift", str(swift),
                        "--python", str(python),
                        "--baseline", str(baseline),
                    ]
                )

        self.assertEqual(code, 0)
        self.assertIn("OK: Swift: 601 tests", captured.getvalue())

    def test_app_flag_exits_zero_when_the_count_matches(self):
        with tempfile.TemporaryDirectory() as directory:
            app = Path(directory) / "app.txt"
            app.write_text(APP_RUN)
            baseline = Path(directory) / "baseline.json"
            baseline.write_text(json.dumps({"app": {"total_tests": 86}}))

            with contextlib.redirect_stdout(io.StringIO()) as captured:
                code = main(["--app", str(app), "--baseline", str(baseline)])

        self.assertEqual(code, 0)
        self.assertIn("OK: App: 86 tests", captured.getvalue())

    def test_app_flag_exits_nonzero_on_a_zero_test_run(self):
        # End-to-end version of the demonstrated bug: `-only-testing:`
        # matching nothing must fail the gate through `main`, not just at the
        # `check_app` level.
        with tempfile.TemporaryDirectory() as directory:
            app = Path(directory) / "app.txt"
            app.write_text(APP_ZERO_TESTS)
            baseline = Path(directory) / "baseline.json"
            baseline.write_text(json.dumps({"app": {"total_tests": 86}}))

            with contextlib.redirect_stderr(io.StringIO()) as captured:
                code = main(["--app", str(app), "--baseline", str(baseline)])

        self.assertEqual(code, 1)
        self.assertIn("FAIL:", captured.getvalue())


if __name__ == "__main__":
    unittest.main()

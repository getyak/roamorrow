import importlib.util
import io
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest

HELPER = Path(__file__).with_name("ci-xctest-progress.py")
SPEC = importlib.util.spec_from_file_location("ci_xctest_progress", HELPER)
progress = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(progress)


class XCTestProgressTests(unittest.TestCase):
    def test_reports_first_assertion_before_eof_and_deduplicates_case_footer(self):
        out, summary = io.StringIO(), io.StringIO()

        def lines():
            yield "/src/Foo.swift:182: error: -[SoloCompassTests.ActivityTests testPinned] : XCTUnwrap failed: PRIVATE\n"
            self.assertIn("::error title=XCTest failure::unit +", out.getvalue())
            self.assertIn("ActivityTests.testPinned", summary.getvalue())
            yield "Test Case '-[SoloCompassTests.ActivityTests testPinned]' failed (1.123 seconds).\n"
            yield "Test Case '-[SoloCompassTests.Foo testFailedDelivery]' passed (0.1 seconds).\n"
            yield "error: expected offline response PRIVATE\n"
            yield "::error::PRIVATE\n"

        progress.stream(lines(), "unit", out, summary)
        self.assertEqual(out.getvalue().count("::error"), 1)
        self.assertNotIn("PRIVATE", out.getvalue() + summary.getvalue())
        self.assertIn("1 pass records", out.getvalue())

    def test_caps_annotations_and_rejects_injected_identifiers(self):
        lines = ["Test Case '-[App.Tests testBad%0A::warning::]' failed (1.0 seconds).\n"]
        lines += [f"Test Case '-[App.Tests testCase{i}]' failed (1.0 seconds).\n" for i in range(9)]
        out = io.StringIO()
        progress.stream(lines, "chat", out)
        self.assertEqual(out.getvalue().count("::error"), 5)
        self.assertNotIn("warning", out.getvalue())

    def test_later_suites_are_visible_after_annotation_limit_without_raw_assertions(self):
        lines = [f"Test Case '-[App.Provider testArea{i}]' failed (1.0 seconds).\n" for i in range(8)]
        lines += ["/src/Foo.swift:22: error: -[App.Reminders testPinned] : PRIVATE\n",
                  "Test Case '-[App.Reminders testPinned]' failed (0.2 seconds).\n"]
        lines += [f"Test Case '-[App.Extra testOther{i}]' failed (1.0 seconds).\n" for i in range(50)]
        out, summary = io.StringIO(), io.StringIO()
        progress.stream(lines, "unit", out, summary)
        self.assertEqual(out.getvalue().count("::error"), 5)
        self.assertEqual(out.getvalue().count("XCTest failure: unit +"), 20)
        for text in (out.getvalue(), summary.getvalue()):
            self.assertEqual(text.count("Reminders.testPinned"), 1)
            self.assertNotIn("PRIVATE", text)
            self.assertNotIn("testOther49", text)

    def test_reports_build_and_startup_failures_without_printing_underlying_errors(self):
        for text, category in [
            ("xcodebuild: error: Unable to find a destination PRIVATE", "simulator or destination"),
            ("error: Code signing PRIVATE", "code signing"),
            ("/PRIVATE/Foo.swift:22:8: error: unknown identifier", "Swift compilation"),
            ("Testing failed: PRIVATE", "test invocation failed"),
        ]:
            with self.subTest(category=category):
                out = io.StringIO()
                progress.stream([text, "** TEST FAILED **"], "unit", out)
                self.assertEqual(out.getvalue().count("::error"), 1)
                self.assertIn(category, out.getvalue())
                self.assertNotIn("PRIVATE", out.getvalue())

    def test_pipeline_keeps_exit_status_and_unabridged_log_even_without_test_case(self):
        with tempfile.TemporaryDirectory() as tmp:
            for code in (0, 65):
                result = subprocess.run(
                    ["bash", "-o", "pipefail", "-c",
                     '(printf "PRIVATE\\n"; exit "$1") | tee full.log | "$2" "$3" unit',
                     "pipeline", str(code), sys.executable, str(HELPER.resolve())],
                    cwd=tmp, env={**os.environ, "GITHUB_STEP_SUMMARY": str(Path(tmp) / "summary")},
                    capture_output=True, text=True, check=False)
                self.assertEqual(result.returncode, code, result.stderr)
                self.assertEqual((Path(tmp) / "full.log").read_text(), "PRIVATE\n")
                self.assertNotIn("PRIVATE", result.stdout)


if __name__ == "__main__":
    unittest.main()

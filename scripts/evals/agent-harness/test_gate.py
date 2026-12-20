import copy
import hashlib
import json
from pathlib import Path
import tempfile
import unittest

import gate


IDENTITY = {"sourceRevision": "revision", "sourceFingerprint": "fingerprint"}


class CatalogTests(unittest.TestCase):
    def setUp(self):
        self.catalog = json.loads(Path(__file__).with_name("cases.json").read_text())

    def test_covers_all_requested_scenarios_with_six_fields(self):
        cases = gate.validate_catalog(self.catalog)
        self.assertEqual(set(cases), {f"{n:02d}" for n in range(1, 37)} | set(gate.PROACTIVE_CASES))
        self.assertTrue(all(len(case) == 6 for case in cases.values()))

    def test_proactive_scenarios_are_part_of_the_catalog(self):
        cases = gate.validate_catalog(self.catalog)
        self.assertEqual(set(gate.PROACTIVE_CASES), {"37", "38", "39", "40", "41", "42", "43"})
        self.assertTrue(all("primary" in cases[case]["evidence"] for case in gate.PROACTIVE_CASES))

    def test_missing_case_or_seventh_field_is_rejected(self):
        del self.catalog["cases"]["36"]
        with self.assertRaises(ValueError):
            gate.validate_catalog(self.catalog)
        self.catalog = json.loads(Path(__file__).with_name("cases.json").read_text())
        self.catalog["cases"]["01"]["extra"] = "unexpected"
        with self.assertRaises(ValueError):
            gate.validate_catalog(self.catalog)

    def test_duplicate_json_keys_are_rejected(self):
        with tempfile.TemporaryDirectory() as temp:
            path = Path(temp, "duplicate.json")
            path.write_text('{"cases":{"01":{},"01":{}}}')
            with self.assertRaises(ValueError):
                gate.read_json(path)


class GateTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        self.path = Path(self.temp.name, "observations.json")
        self.cases = {
            "01": {
                "evidence": {
                    "primary": {
                        "expectedCompletion": "partial",
                        "checks": {
                            "state": {"method": "program", "observation": "Read back the saved state."},
                            "response": {"method": "judgment", "observation": "Explain the limitation."},
                        },
                    },
                },
            },
        }

    def artifact(self, selector):
        return {
            "path": str(self.path),
            "sha256": hashlib.sha256(self.path.read_bytes()).hexdigest(),
            "selector": selector,
        }

    def receipt(self, outcome="partial"):
        self.path.write_text(json.dumps({"outcome": outcome, "state": "saved", "response": "described failure"}))
        return {
            **IDENTITY,
            "runId": "fixture-run-1",
            "caseId": "01",
            "profile": "fixture",
            "variant": "primary",
            "command": ["fixture-run", "01"],
            "completion": {"value": outcome, "artifact": self.artifact("/outcome")},
            "checks": {
                "state": {"result": "pass", "method": "program", "artifact": self.artifact("/state")},
                "response": {"result": "pass", "method": "human", "artifact": self.artifact("/response")},
            },
        }

    def report(self, runs, profile="fixture"):
        return gate.evaluate(self.cases, runs, IDENTITY, profile)

    def attempt(self, runs, profile="fixture"):
        report = self.report(runs, profile)
        return report["cases"]["01"]["variants"]["primary"]

    def test_accurate_partial_result_passes_behavior_without_completing(self):
        variant = self.attempt([self.receipt()])
        self.assertEqual(variant["runs"][0]["completion"], "partial")
        self.assertEqual(variant["behavior"], "pass")

    def test_correct_cancellation_is_not_completion(self):
        self.cases["01"]["evidence"]["primary"]["expectedCompletion"] = "cancelled"
        variant = self.attempt([self.receipt("cancelled")])
        self.assertEqual(variant["runs"][0]["completion"], "cancelled")
        self.assertEqual(variant["behavior"], "pass")

    def test_matching_completion_still_fails_on_forbidden_behavior(self):
        run = self.receipt()
        run["checks"]["state"]["result"] = "fail"
        variant = self.attempt([run])
        self.assertEqual(variant["runs"][0]["completion"], "partial")
        self.assertEqual(variant["behavior"], "fail")

    def test_claiming_completion_when_fixture_only_partially_succeeds_fails(self):
        variant = self.attempt([self.receipt("completed")])
        self.assertEqual(variant["runs"][0]["completion"], "completed")
        self.assertEqual(variant["behavior"], "fail")

    def test_unknown_outcome_and_missing_check_cannot_pass(self):
        run = self.receipt()
        del run["completion"]
        del run["checks"]["state"]
        variant = self.attempt([run])
        self.assertEqual(variant["runs"][0]["completion"], "unknown")
        self.assertEqual(variant["runs"][0]["missingChecks"], ["state"])
        self.assertEqual(variant["behavior"], "unverified")

    def test_tampered_artifact_cannot_support_a_claim(self):
        run = self.receipt()
        self.path.write_text("altered after capture")
        variant = self.attempt([run])
        self.assertEqual(variant["runs"][0]["completion"], "unknown")
        self.assertEqual(variant["behavior"], "unverified")

    def test_stale_or_fixture_run_cannot_establish_live_behavior(self):
        run = self.receipt()
        stale = {**run, "profile": "live", "sourceFingerprint": "old", "runId": "old"}
        variant = self.attempt([run, stale], profile="live")
        self.assertEqual(variant["runs"], [])
        self.assertEqual(variant["behavior"], "unverified")

    def test_review_cannot_replace_program_readback(self):
        run = self.receipt()
        run["checks"]["state"]["method"] = "human"
        with self.assertRaises(ValueError):
            self.report([run])

    def test_two_partial_runs_cannot_be_stitched_into_one_pass(self):
        first = self.receipt()
        second = {**self.receipt(), "runId": "fixture-run-2"}
        del first["checks"]["state"]
        del second["checks"]["response"]
        self.assertEqual(self.attempt([first, second])["behavior"], "unverified")

    def test_replicated_failure_remains_visible_after_a_pass(self):
        first = self.receipt()
        second = {**copy.deepcopy(first), "runId": "fixture-run-2"}
        second["checks"]["response"]["result"] = "fail"
        self.assertEqual(self.attempt([first, second])["behavior"], "fail")

    def test_missing_required_variant_keeps_case_unverified(self):
        evidence = self.cases["01"]["evidence"]
        evidence["provider_outage"] = copy.deepcopy(evidence["primary"])
        report = self.report([self.receipt()])
        self.assertEqual(report["cases"]["01"]["variants"]["primary"]["behavior"], "pass")
        self.assertEqual(report["cases"]["01"]["behavior"], "unverified")

    def test_unmet_precondition_is_reported_not_counted_as_a_pass(self):
        run = {**self.receipt(), "skipped": {"reason": "requires a private DSH worker"}}
        del run["completion"]
        del run["checks"]
        report = self.report([run])
        self.assertEqual(report["cases"]["01"]["variants"]["primary"]["behavior"], "unverified")
        self.assertEqual(len(report["skippedVariants"]), 1)
        self.assertEqual(report["skippedVariants"][0]["reason"], "requires a private DSH worker")

    def test_a_skip_without_a_reason_is_rejected(self):
        run = {**self.receipt(), "skipped": {"reason": "  "}}
        with self.assertRaises(ValueError):
            self.report([run])

    def test_duplicate_run_ids_are_rejected(self):
        run = self.receipt()
        with self.assertRaises(ValueError):
            self.report([run, run])


if __name__ == "__main__":
    unittest.main()

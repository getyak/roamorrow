import hashlib
import json
from pathlib import Path
import tempfile
import unittest

from gate import evaluate_profile, score_cases, verify_receipts
from synthetic_receipts import GO, NATIVE, check_producers


class DailyBriefEvalGateTests(unittest.TestCase):
    def setUp(self):
        self.cases = [{"id": "P01", "requiredLayers": ["production", "native"],
                       "syntheticLayers": ["notification_fixture", "native"]}]
        self.revision = "evaluation-commit"
        self.fingerprint = "evaluation-source"

    def run_with(self, profile, layers, *, revision=None, exit_code=0):
        return {
            "profile": profile,
            "sourceRevision": revision or self.revision,
            "sourceFingerprint": self.fingerprint,
            "exitCode": exit_code,
            "command": ["test"],
            "records": [{"caseId": "P01", "layer": layer, "status": "pass", "evidence": "fixture.log"}
                        for layer in layers],
        }

    def evaluate(self, profile, *runs):
        return evaluate_profile(self.cases, runs, self.revision, self.fingerprint, profile)

    def test_fixture_receipts_cannot_satisfy_live_gate(self):
        synthetic = self.run_with("synthetic", ["native", "notification_fixture"])
        self.assertEqual(self.evaluate("synthetic", synthetic)["counts"]["pass"], 1)
        live = self.evaluate("live", synthetic)
        self.assertEqual(live["counts"]["unverified"], 1)
        self.assertEqual(live["cases"][0]["missingLayers"], ["production", "native"])

    def test_synthetic_gate_never_accepts_stale_or_failed_run(self):
        stale = self.run_with("synthetic", ["native", "notification_fixture"], revision="old")
        bad = self.run_with("synthetic", ["native", "notification_fixture"], exit_code=1)
        self.assertEqual(self.evaluate("synthetic", stale, bad)["counts"]["unverified"], 1)

    def test_live_preserves_pre_profile_receipts(self):
        live = self.run_with("live", ["native", "production"])
        live.pop("profile")
        self.assertEqual(self.evaluate("live", live)["counts"]["pass"], 1)
        self.assertEqual(self.evaluate("synthetic", live)["counts"]["unverified"], 1)

    def test_synthetic_definition_does_not_require_live_infrastructure(self):
        manifest = json.loads(Path(__file__).with_name("cases.json").read_text())
        self.assertEqual(len(manifest["cases"]), 24)
        for row in score_cases(manifest["cases"], "synthetic"):
            self.assertTrue(row["requiredLayers"])
            self.assertTrue(set(row["requiredLayers"]).isdisjoint({"live_model", "provider", "production"}))
            supplied = set()
            for source in (GO, NATIVE):
                if row["id"] in source:
                    supplied.update(source[row["id"]][0].split())
            if row["id"] == "X03":
                supplied.update(("contract", "model_fixture", "provider_fixture", "sdk_runtime"))
            self.assertEqual(set(row["requiredLayers"]), supplied, row["id"])

    def test_modified_or_missing_synthetic_output_is_rejected(self):
        identity = {"sourceRevision": self.revision, "sourceFingerprint": self.fingerprint}
        with tempfile.TemporaryDirectory() as directory:
            file = Path(directory) / "raw.log"
            file.write_bytes(b"original verified test output")
            artifact = {"evidence": str(file), "sha256": hashlib.sha256(file.read_bytes()).hexdigest()}
            run = self.run_with("synthetic", ["native", "notification_fixture"])
            run["producerReports"] = [artifact]
            for record in run["records"]:
                record.update(artifact)
            verify_receipts([run], identity)
            file.write_bytes(b"changed output")
            with self.assertRaises(ValueError):
                verify_receipts([run], identity)
            file.unlink()
            with self.assertRaises(ValueError):
                verify_receipts([run], identity)

    def test_failed_producer_cannot_promote_preexisting_log(self):
        identity = {"sourceRevision": self.revision, "sourceFingerprint": self.fingerprint}
        with tempfile.TemporaryDirectory() as directory:
            status = Path(directory) / "status.json"
            status.write_text(json.dumps({**identity, "producer": "go", "sourceStable": True,
                                          "exitCode": 1, "command": ["go", "test"], "artifacts": []}))
            with self.assertRaisesRegex(ValueError, "exit code zero"):
                check_producers([status], identity, {"go": []})

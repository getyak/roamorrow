import importlib.util
import unittest
import tempfile
from pathlib import Path


def implementation():
    spec = importlib.util.spec_from_file_location("travel_eval", Path(__file__).with_name("run.py"))
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


class EvidenceTests(unittest.TestCase):
    def setUp(self):
        self.api = implementation()
        self.cases = [{"id": "A01", "title": "Read source", "requiredLayers": ["contract", "real_source"]}]

    def evidence(self, status="pass", layer="contract", revision="abc", exit_code=0):
        return {"sourceRevision": revision, "command": ["go", "test"], "exitCode": exit_code,
                "records": [{"caseId": "A01", "layer": layer, "status": status, "evidence": "test-run.json"}]}

    def test_contract_pass_does_not_certify_real_source(self):
        got = self.api.evaluate(self.cases, [self.evidence()], "abc")
        self.assertEqual(got["cases"][0]["status"], "unverified")
        self.assertEqual(got["cases"][0]["missingLayers"], ["real_source"])

    def test_failure_wins_regardless_of_input_order(self):
        for inputs in [[self.evidence("fail"), self.evidence()], [self.evidence(), self.evidence("fail")]]:
            self.assertEqual(self.api.evaluate(self.cases, inputs, "abc")["cases"][0]["status"], "fail")

    def test_stale_or_failed_commands_cannot_provide_pass_evidence(self):
        for evidence in [self.evidence(revision="old"), self.evidence(exit_code=1)]:
            got = self.api.evaluate(self.cases, [evidence], "abc")
            self.assertEqual(got["cases"][0]["status"], "unverified")

    def test_all_required_layers_with_current_revision_pass(self):
        got = self.api.evaluate(self.cases, [self.evidence(), self.evidence(layer="real_source")], "abc")
        self.assertEqual(got["cases"][0]["status"], "pass")
        self.assertEqual(got["counts"], {"pass": 1, "fail": 0, "unverified": 0})

    def test_same_revision_with_different_worktree_content_is_stale(self):
        evidence = self.evidence()
        evidence["sourceFingerprint"] = "before-edit"
        got = self.api.evaluate(self.cases, [evidence], "abc", fingerprint="after-edit")
        self.assertEqual(got["cases"][0]["status"], "unverified")

    def test_live_and_postgres_tests_keep_their_own_evidence_layer(self):
        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory) / "go.jsonl"
            path.write_text('{"Action":"pass","Test":"TestRealSourceA01Article"}\n'
                            '{"Action":"pass","Test":"TestPostgresA25CAS"}\n')
            run = self.api.import_go(path, "abc", "fingerprint", 0)
            self.assertEqual([r["layer"] for r in run["records"]], ["real_source", "postgres"])

    def test_unknown_case_or_unattributed_evidence_is_rejected(self):
        evidence = self.evidence()
        evidence["records"][0]["caseId"] = "A99"
        with self.assertRaises(ValueError):
            self.api.evaluate(self.cases, [evidence], "abc")
        evidence = self.evidence()
        evidence["records"][0]["evidence"] = ""
        with self.assertRaises(ValueError):
            self.api.evaluate(self.cases, [evidence], "abc")


if __name__ == "__main__":
    unittest.main()

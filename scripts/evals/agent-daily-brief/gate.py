#!/usr/bin/env python3
"""Score version-matched daily brief evidence using the repo's existing gate."""

import argparse
import hashlib
import json
from pathlib import Path
import runpy


DIRECTORY = Path(__file__).resolve().parent
SCORER = runpy.run_path(str(DIRECTORY.parent / "link-to-trip" / "run.py"))
SYNTHETIC_LAYERS = {
    "contract", "postgres", "native", "model_fixture", "provider_fixture",
    "notification_fixture", "sdk_runtime",
}


def source_identity():
    revision, fingerprint = SCORER["source_identity"](DIRECTORY.parents[2], extra_suffixes=(".mjs", "Dockerfile"))
    return {"sourceRevision": revision, "sourceFingerprint": fingerprint}


def verified_artifact(artifact):
    try:
        with Path(artifact["evidence"]).open("rb") as stream:
            digest = hashlib.file_digest(stream, "sha256").hexdigest()
        return digest == artifact["sha256"]
    except (KeyError, OSError):
        return False


def verify_receipts(runs, identity):
    for run in runs:
        if run.get("profile") != "synthetic" or any(run.get(key) != value for key, value in identity.items()):
            continue
        if not run.get("producerReports") or not all(verified_artifact(item) for item in run["producerReports"]):
            raise ValueError("invalid synthetic producer reports")
        for record in run.get("records", []):
            if record["status"] != "pass":
                continue
            if not all(verified_artifact(item) for item in (record, *record.get("sourceArtifacts", []))):
                raise ValueError(f"invalid synthetic artifact for {record['caseId']} / {record['layer']}")


def score_cases(cases, profile):
    if profile == "live":
        return cases
    selected = []
    for case in cases:
        layers = case["syntheticLayers"]
        if not layers or not set(layers).issubset(SYNTHETIC_LAYERS):
            raise ValueError(f"invalid synthetic layers for {case['id']}")
        selected.append({**case, "requiredLayers": layers})
    return selected


def evaluate_profile(cases, runs, revision, fingerprint, profile):
    layers = SYNTHETIC_LAYERS if profile == "synthetic" else SCORER["LAYERS"]
    selected = [run for run in runs if run.get("profile", "live") == profile]
    report = SCORER["evaluate"](
        score_cases(cases, profile), selected, revision, fingerprint, allowed_layers=layers,
    )
    return {"profile": profile, **report}


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--evidence", type=Path, action="append", default=[])
    parser.add_argument("--output", type=Path)
    parser.add_argument("--identity", action="store_true")
    parser.add_argument("--profile", choices=("live", "synthetic"), default="live")
    args = parser.parse_args()

    identity = source_identity()
    if args.identity:
        print(json.dumps(identity))
        return 0
    if args.output is None:
        parser.error("--output is required unless --identity is set")
    cases = json.loads((DIRECTORY / "cases.json").read_text())["cases"]
    runs = [json.loads(path.read_text()) for path in args.evidence]
    if args.profile == "synthetic":
        verify_receipts(runs, identity)
    report = evaluate_profile(cases, runs, identity["sourceRevision"], identity["sourceFingerprint"], args.profile)
    args.output.parent.mkdir(parents=True, exist_ok=True)
    args.output.write_text(json.dumps(report, ensure_ascii=False, indent=2) + "\n")
    print(json.dumps(report["counts"]))
    if report["counts"]["fail"]:
        return 1
    return 2 if report["counts"]["unverified"] else 0


if __name__ == "__main__":
    raise SystemExit(main())

#!/usr/bin/env python3
"""Aggregate attributed eval evidence; absent/stale evidence never passes.

This is an evidence gate, not a mock implementation of the travel feature.
Producers run the production Go/Swift/native/provider paths and retain their
raw outputs. A contract pass cannot stand in for another required layer.
"""

import argparse
import hashlib
import json
import re
import subprocess
from pathlib import Path


LAYERS = {"contract", "native", "real_source", "provider", "postgres", "live_model", "production"}


def evaluate(cases, evidence_runs, revision, fingerprint=None, *, allowed_layers=LAYERS):
    by_id = {case["id"]: case for case in cases}
    if len(by_id) != len(cases):
        raise ValueError("duplicate case IDs")
    observed = {case_id: [] for case_id in by_id}
    for run in evidence_runs:
        if not isinstance(run.get("command"), list) or not run["command"]:
            raise ValueError("evidence needs its producing command")
        current = run.get("sourceRevision") == revision
        if fingerprint is not None:
            current = current and run.get("sourceFingerprint") == fingerprint
        for record in run.get("records", []):
            case_id = record.get("caseId")
            if case_id not in by_id or record.get("layer") not in allowed_layers:
                raise ValueError("unknown case or evidence layer")
            if record.get("status") not in {"pass", "fail", "unverified"} or not record.get("evidence"):
                raise ValueError("invalid or unattributed evidence")
            if not current:
                continue
            if record["status"] == "pass" and run.get("exitCode") != 0:
                continue
            observed[case_id].append(record)
    rows = []
    for case in cases:
        records = observed[case["id"]]
        passed = {r["layer"] for r in records if r["status"] == "pass"}
        missing = [layer for layer in case["requiredLayers"] if layer not in passed]
        status = "fail" if any(r["status"] == "fail" for r in records) else "unverified" if missing else "pass"
        rows.append({**case, "status": status, "missingLayers": missing, "evidence": records})
    return {"sourceRevision": revision, "sourceFingerprint": fingerprint, "cases": rows,
            "counts": {status: sum(row["status"] == status for row in rows) for status in ["pass", "fail", "unverified"]}}


def source_identity(root, *, extra_suffixes=()):
    revision = subprocess.check_output(["git", "rev-parse", "HEAD"], cwd=root, text=True).strip()
    tracked = subprocess.check_output(["git", "ls-files", "-z"], cwd=root).split(b"\0")
    untracked = subprocess.check_output(["git", "ls-files", "--others", "--exclude-standard", "-z"], cwd=root).split(b"\0")
    digest = hashlib.sha256()
    for raw in sorted(set(tracked + untracked)):
        if not raw:
            continue
        relative = raw.decode()
        if not relative.endswith((".go", ".swift", ".ts", ".tsx", ".py", ".sh", ".sql", ".strings", ".json", ".yml", ".yaml", ".plist", ".pbxproj", ".resolved", ".lock", "go.mod", "go.sum") + extra_suffixes):
            continue
        path = root / relative
        digest.update(raw)
        digest.update(path.read_bytes() if path.is_file() else b"DELETED")
    return revision, digest.hexdigest()


def import_go(path, revision, fingerprint, exit_code):
    records = []
    for line in path.read_text().splitlines():
        try:
            event = json.loads(line)
        except json.JSONDecodeError:
            continue
        if event.get("Action") not in {"pass", "fail", "skip"} or not event.get("Test"):
            continue
        for case_id in set(re.findall(r"A\d{2}", event["Test"])):
            layer = "real_source" if event["Test"].startswith("TestRealSource") else "postgres" if event["Test"].startswith("TestPostgres") else "contract"
            records.append({"caseId": case_id, "layer": layer,
                            "status": {"pass": "pass", "fail": "fail", "skip": "unverified"}[event["Action"]],
                            "evidence": str(path.resolve()), "test": event["Test"]})
    return {"sourceRevision": revision, "sourceFingerprint": fingerprint,
            "command": ["go", "test", "-json", "./internal/travel"], "exitCode": exit_code, "records": records}


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--evidence", action="append", default=[], type=Path)
    parser.add_argument("--output", required=True, type=Path)
    parser.add_argument("--identity", action="store_true", help="print current source identity without running evals")
    args = parser.parse_args()
    root = Path(__file__).resolve().parents[3]
    revision, fingerprint = source_identity(root)
    if args.identity:
        print(json.dumps({"sourceRevision": revision, "sourceFingerprint": fingerprint}))
        return
    cases = json.loads(Path(__file__).with_name("cases.json").read_text())["cases"]
    report = evaluate(cases, [json.loads(path.read_text()) for path in args.evidence], revision, fingerprint)
    args.output.parent.mkdir(parents=True, exist_ok=True)
    args.output.write_text(json.dumps(report, ensure_ascii=False, indent=2) + "\n")
    print(json.dumps(report["counts"]))
    raise SystemExit(1 if report["counts"]["fail"] else 2 if report["counts"]["unverified"] else 0)


if __name__ == "__main__":
    main()

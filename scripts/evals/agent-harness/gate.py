#!/usr/bin/env python3
"""Validate the Agent acceptance catalog and score attributed run evidence."""

import argparse
import hashlib
import json
from pathlib import Path
import runpy

DIRECTORY = Path(__file__).resolve().parent
CASE_FIELDS = {
    "initialConditions", "userInput", "followUpActions",
    "requiredResults", "forbiddenBehaviors", "evidence",
}
COMPLETIONS = ("completed", "partial", "incomplete", "cancelled")
# The proactive-companion scenarios live next to the original catalog.
PROACTIVE_CASES = ("37", "38", "39", "40", "41", "42", "43")
BEHAVIORS = ("pass", "fail", "unverified")
METHODS = {"program": {"program"}, "judgment": {"human", "model"}}


def unique_object(pairs):
    result = {}
    for key, value in pairs:
        if key in result:
            raise ValueError(f"duplicate JSON key: {key}")
        result[key] = value
    return result


def read_json(path):
    return json.loads(path.read_text(encoding="utf-8"), object_pairs_hook=unique_object)


def nonempty_text(value):
    return isinstance(value, str) and bool(value.strip())


def text_list(value):
    return isinstance(value, list) and bool(value) and all(map(nonempty_text, value))


def validate_catalog(catalog):
    if not isinstance(catalog, dict) or type(catalog.get("version")) is not int or catalog["version"] != 1:
        raise ValueError("catalog must use version 1")
    cases = catalog.get("cases", {})
    required = {f"{n:02d}" for n in range(1, 37)} | set(PROACTIVE_CASES)
    if not isinstance(cases, dict) or set(cases) != required:
        raise ValueError("catalog must contain scenarios 01–36 and the proactive set 37–43 exactly once")

    for case_id, case in cases.items():
        if not isinstance(case, dict) or set(case) != CASE_FIELDS:
            raise ValueError(f"{case_id}: every case must have exactly the six required fields")
        if not nonempty_text(case["userInput"]):
            raise ValueError(f"{case_id}: missing user input")
        for field in CASE_FIELDS - {"userInput", "evidence"}:
            if not text_list(case[field]):
                raise ValueError(f"{case_id}: missing or invalid {field}")

        variants = case["evidence"]
        if not isinstance(variants, dict) or "primary" not in variants:
            raise ValueError(f"{case_id}: missing primary evidence")
        for variant, rubric in variants.items():
            if (
                not isinstance(rubric, dict)
                or set(rubric) != {"expectedCompletion", "checks"}
                or rubric["expectedCompletion"] not in COMPLETIONS
            ):
                raise ValueError(f"{case_id}/{variant}: invalid expected completion")
            checks = rubric["checks"]
            if not isinstance(checks, dict) or not checks:
                raise ValueError(f"{case_id}/{variant}: needs evidence checks")
            for check, criterion in checks.items():
                if not isinstance(criterion, dict) or set(criterion) != {"method", "observation"}:
                    raise ValueError(f"{case_id}/{variant}/{check}: invalid evidence criterion")
                if criterion["method"] not in METHODS or not nonempty_text(criterion["observation"]):
                    raise ValueError(f"{case_id}/{variant}/{check}: invalid evidence method or observation")
            if all(criterion["method"] != "program" for criterion in checks.values()):
                raise ValueError(f"{case_id}/{variant}: needs a program check")
    return cases


def source_identity():
    existing = runpy.run_path(str(DIRECTORY.parent / "link-to-trip" / "run.py"))
    revision, fingerprint = existing["source_identity"](
        DIRECTORY.parents[2], extra_suffixes=(".mjs", "Dockerfile"),
    )
    return {"sourceRevision": revision, "sourceFingerprint": fingerprint}


def valid_artifact(artifact, digests):
    if (
        not isinstance(artifact, dict)
        or not all(nonempty_text(artifact.get(key)) for key in ("path", "sha256", "selector"))
    ):
        raise ValueError("evidence artifact requires path, sha256 and selector")
    path = Path(artifact["path"])
    if not path.is_absolute():
        raise ValueError("use an absolute artifact path")
    if path not in digests:
        digests[path] = None
        if path.is_file():
            try:
                with path.open("rb") as stream:
                    digests[path] = hashlib.file_digest(stream, "sha256").hexdigest()
            except OSError:
                pass
    return digests[path] == artifact["sha256"]


def grade_run(run, rubric, digests):
    completion = run.get("completion")
    outcome = "unknown"
    if completion is not None:
        if not isinstance(completion, dict) or completion.get("value") not in COMPLETIONS:
            raise ValueError("invalid completion value")
        if valid_artifact(completion.get("artifact"), digests):
            outcome = completion["value"]

    checks = run.get("checks", {})
    if not isinstance(checks, dict) or set(checks) - set(rubric["checks"]):
        raise ValueError("unknown or invalid evidence checks")
    verified = {}
    for check, claim in checks.items():
        method = rubric["checks"][check]["method"]
        if (
            not isinstance(claim, dict)
            or claim.get("method") not in METHODS[method]
            or claim.get("result") not in {"pass", "fail"}
        ):
            raise ValueError(f"invalid check result or method for {check}")
        if valid_artifact(claim.get("artifact"), digests):
            verified[check] = claim
    missing = sorted(set(rubric["checks"]) - set(verified))
    failed = sorted(check for check, claim in verified.items() if claim["result"] == "fail")
    if failed or outcome not in {"unknown", rubric["expectedCompletion"]}:
        behavior = "fail"
    elif missing or outcome == "unknown":
        behavior = "unverified"
    else:
        behavior = "pass"
    return {
        "runId": run["runId"],
        "command": run["command"],
        "completion": outcome,
        "completionEvidence": completion["artifact"] if outcome != "unknown" else None,
        "behavior": behavior,
        "failedChecks": failed,
        "missingChecks": missing,
        "checks": verified,
    }


def combine(behaviors):
    if "fail" in behaviors:
        return "fail"
    if not behaviors or "unverified" in behaviors:
        return "unverified"
    return "pass"


def evaluate(cases, runs, identity, profile):
    grouped = {
        (case_id, variant): []
        for case_id, case in cases.items()
        for variant in case["evidence"]
    }
    ignored = {"differentProfile": 0, "staleSource": 0}
    skipped = []
    run_ids = set()
    digests = {}
    for run in runs:
        key = (run.get("caseId"), run.get("variant"))
        run_id = run.get("runId")
        if (
            key not in grouped
            or not nonempty_text(run_id)
            or run.get("profile") not in {"fixture", "live"}
            or not text_list(run.get("command"))
            or not all(nonempty_text(run.get(field)) for field in identity)
        ):
            raise ValueError("run needs known case/variant and valid ID, profile, command and source identity")
        if run_id in run_ids:
            raise ValueError(f"duplicate run ID: {run_id}")
        run_ids.add(run_id)
        if run["profile"] != profile:
            ignored["differentProfile"] += 1
            continue
        if any(run[field] != value for field, value in identity.items()):
            ignored["staleSource"] += 1
            continue
        if "skipped" in run:
            # An unmet precondition is reported, never silently counted as a
            # pass and never hidden inside "unverified".
            reason = run["skipped"]
            if not isinstance(reason, dict) or not nonempty_text(reason.get("reason")):
                raise ValueError("a skipped run needs a non-empty reason")
            skipped.append({
                "caseId": key[0],
                "variant": key[1],
                "runId": run_id,
                "reason": reason["reason"],
            })
            continue
        grouped[key].append(grade_run(run, cases[key[0]]["evidence"][key[1]], digests))

    rows = {}
    for case_id, case in sorted(cases.items()):
        variants = {}
        for name, rubric in case["evidence"].items():
            attempts = grouped[case_id, name]
            variants[name] = {
                "expectedCompletion": rubric["expectedCompletion"],
                "behavior": combine([attempt["behavior"] for attempt in attempts]),
                "runs": attempts,
            }
        behavior = combine([variant["behavior"] for variant in variants.values()])
        rows[case_id] = {"behavior": behavior, "variants": variants}

    outcomes = [attempt["completion"] for attempts in grouped.values() for attempt in attempts]
    return {
        **identity,
        "profile": profile,
        "caseBehavior": {status: sum(row["behavior"] == status for row in rows.values()) for status in BEHAVIORS},
        "observedRunCompletion": {outcome: outcomes.count(outcome) for outcome in (*COMPLETIONS, "unknown")},
        "ignoredRuns": ignored,
        "skippedVariants": skipped,
        "cases": rows,
    }


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    modes = parser.add_mutually_exclusive_group()
    modes.add_argument("--validate", action="store_true", help="validate every case in the catalog")
    modes.add_argument("--case", metavar="NN", help="show the six fields of one case")
    modes.add_argument("--identity", action="store_true", help="show current revision and source fingerprint")
    parser.add_argument("--profile", choices=("fixture", "live"), default="live")
    parser.add_argument("--evidence", type=Path, action="append", default=[], help="JSON receipt file for one attempt")
    parser.add_argument("--output", type=Path, help="write the full evidence report")
    args = parser.parse_args()

    try:
        cases = validate_catalog(read_json(DIRECTORY / "cases.json"))
        if args.validate:
            print(f"{len(cases)} cases, {sum(len(case['evidence']) for case in cases.values())} variants")
            return 0
        if args.case:
            if args.case not in cases:
                parser.error("--case must be a two-digit ID from the catalog")
            print(json.dumps(cases[args.case], ensure_ascii=False, indent=2))
            return 0
        identity = source_identity()
        if args.identity:
            print(json.dumps(identity))
            return 0
        if args.output is None:
            parser.error("--output is required to score evidence")
        report = evaluate(cases, [read_json(path) for path in args.evidence], identity, args.profile)
        args.output.write_text(json.dumps(report, ensure_ascii=False, indent=2) + "\n", encoding="utf-8")
    except (OSError, ValueError, TypeError, AttributeError) as error:
        parser.error(str(error))
    print(json.dumps({key: report[key] for key in ("caseBehavior", "observedRunCompletion", "ignoredRuns", "skippedVariants")}))
    if report["caseBehavior"]["fail"]:
        return 1
    return 2 if report["caseBehavior"]["unverified"] else 0


if __name__ == "__main__":
    raise SystemExit(main())

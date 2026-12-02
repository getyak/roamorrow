#!/usr/bin/env python3
"""Build synthetic evidence from Go, XCTest and pinned DSH runner output."""

import argparse
import hashlib
import json
from pathlib import Path
import re

from gate import DIRECTORY, evaluate_profile, source_identity, verified_artifact


GO = {
    "B01": ("contract postgres model_fixture", [
        "TestDailyBriefB01ProjectsOnlyAuthorizedYesterdaySummary",
        "TestEvalB01B03ManualBriefReadbackUsesChosenDestination",
    ]),
    "B02": ("contract postgres", [
        "TestEvalB02PartialUnknownUnsyncedEmptyAndRevoked",
        "TestEvalB02PrunesAgedReceiptsAndBoundsDeviceTransitions",
    ]),
    "B03": ("contract provider_fixture model_fixture", ["TestEvalB01B03ManualBriefReadbackUsesChosenDestination"]),
    "B04": ("contract postgres", [
        "TestDailyBriefB04CanceledRunCannotReturnAReport",
        "TestPostgresDailyBriefFootprintDeletionFencesStaleWork",
        "TestPostgresDailyBriefScheduleLimitAndAccountClosure",
    ]),
    "B05": ("contract postgres", [
        "TestDailyBriefB03B05ProviderAndRankCannotInventVenue",
        "TestPostgresDailyBriefS01S04RunsFromAuthenticatedSchedule",
    ]),
    "S01": ("contract postgres", [
        "TestDailyBriefS01ScheduleRequiresVerifiedOwnerAndExplicitSettings",
        "TestPostgresDailyBriefS01S04RunsFromAuthenticatedSchedule",
    ]),
    "S02": ("contract postgres", [
        "TestNextRunAtKeepsNineLocalThroughDST",
        "TestNextRunAtHandlesLocalClockGapAndFold",
        "TestPostgresDailyBriefS02TimeZoneChangeRecomputesOnlyFuture",
    ]),
    "S03": ("contract postgres", ["TestPostgresDailyBriefLifecycle", "TestPostgresDailyBriefMissedRetryAndEdit"]),
    "S04": ("contract postgres", ["TestPostgresDailyBriefLifecycle", "TestPostgresDailyBriefS01S04RunsFromAuthenticatedSchedule"]),
    "S05": ("contract postgres", ["TestEvalS05AuthenticatedEditPauseResumeCancelWithoutDuplicate"]),
    "P01": ("contract postgres notification_fixture", ["TestEvalP01ReadableReportPrecedesSignedAPNsDelivery"]),
    "P02": ("contract postgres", ["TestEvalP02DisabledNotificationStillProducesReadableReports"]),
    "P03": ("contract postgres notification_fixture", ["TestEvalP03DeviceRetirementAccountRebindAndOfflineLease"]),
    "P04": ("contract postgres notification_fixture", ["TestEvalP04ActualSenderRetriesOnlyDefiniteFailure"]),
}

NATIVE = {
    "N01": ("contract native model_fixture provider_fixture", ["testEvalN01CurrentLocationGroundsAnOpenableCard"]),
    "N02": ("contract native model_fixture", ["testEvalN02MapRequestUsesSelectedAreaWithoutReadingLocation"]),
    "N03": ("contract native", ["testEvalN03DeniedStaleAndReducedKeepTheirOwnScope"]),
    "N04": ("contract native model_fixture provider_fixture", ["testEvalN04QualifiesOnlySourcedConditionsAndActualWalkingETA"]),
    "N05": ("contract native model_fixture provider_fixture", ["testEvalN05EmptyAndUnavailableProduceDifferentGroundedStates"]),
    "N06": ("contract native", [
        "testEvalN06RevokedLateSearchCannotOverwriteNewArea",
        "testEvalN06MapPanRevokesProviderAndModelContinuation",
    ]),
    "N07": ("contract native", ["testEvalN07DeliveredCardReopensAfterReloadWithoutNewCalls"]),
    "B02": ("native", [
        "testEvalB02FootprintSyncStatesRemainDistinctInReport",
        "testDayReceiptChecksYesterdayOnlyIncludingRejectedAndOverlappingUploads",
    ]),
    "S01": ("native", [
        "testDailyBriefRequestPrefillsConfirmationWithExplicitTimeZone",
        "testConfirmedScheduleUsesVerifiedTransportAndReadsBackServerTime",
    ]),
    "S05": ("native", ["testEvalS05ConfirmedEditPauseResumeAndDeleteReadServerRevision"]),
    "P01": ("native", ["testEvalP01SyntheticNotificationTapReadsTheSameCommittedReport"]),
    "P02": ("native", [
        "testEvalP02DisabledReminderLeavesReportReadable",
        "testEvalP02SystemPermissionChangeDisablesPreviouslyAuthorizedDelivery",
    ]),
    "P03": ("native", ["testEvalP03SharedDeviceTapUsesNewAccountAndCannotReadOldReport"]),
    "X01": ("contract native model_fixture provider_fixture", [
        "testEvalX01UsesNamedYesterdayVisitsPrivatelyAndKeepsCoverageUncertain",
        "testEvalX01RevokedFootprintLeaseDiscardsLatePlaceResults",
        "testEvalX01NamedWalkingOriginNeverUsesGPSOrFootprints",
        "testCompanionVisitHistoryKeepsClosedMidnightOverlapWithinItsWindow",
    ]),
    "X02": ("contract native model_fixture", ["testEvalX02ToolTextCannotAuthorizeAnyWriteOrExternalTool"]),
    "X03": ("native", ["testX03PairedSwiftRuntimeScenarios"]),
}


def go_status(path):
    status = {}
    with path.open() as stream:
        for line in stream:
            event = json.loads(line)
            if event.get("Action") == "fail" and not event.get("Test"):
                raise ValueError(f"Go package failed: {event.get('Package')}")
            if event.get("Action") in {"pass", "fail", "skip"} and event.get("Test"):
                name = event["Test"]
                if status.get(name) != "fail":
                    status[name] = event["Action"]
    return status


def native_status(node):
    if node.get("nodeType") == "Test Case":
        test = node["nodeIdentifier"].split("/")[-1].removesuffix("()")
        yield test, {"Passed": "pass", "Failed": "fail"}.get(node.get("result"), "skip")
    for child in node.get("testNodes", []) + node.get("children", []):
        yield from native_status(child)


def evidence(path):
    with path.open("rb") as stream:
        return {"evidence": str(path.resolve()), "sha256": hashlib.file_digest(stream, "sha256").hexdigest()}


def check_producers(status_paths, identity, required_artifacts):
    runs = {}
    for path in status_paths:
        run = json.loads(path.read_text())
        producer = run.get("producer")
        if producer in runs or producer not in required_artifacts:
            raise ValueError(f"unknown or repeated synthetic producer: {producer}")
        if any(run.get(key) != value for key, value in identity.items()):
            raise ValueError(f"{producer} source identity does not match")
        if run.get("exitCode") != 0 or run.get("sourceStable") is not True or not run.get("command"):
            raise ValueError(f"{producer} did not complete with stable source and exit code zero")
        artifacts = run.get("artifacts", [])
        present = {item["evidence"] for item in artifacts}
        if not {str(path.resolve()) for path in required_artifacts[producer]}.issubset(present):
            raise ValueError(f"{producer} runner did not record all required artifacts")
        if not all(verified_artifact(artifact) for artifact in artifacts):
            raise ValueError(f"{producer} artifact was removed or changed")
        runs[producer] = run
    if set(runs) != set(required_artifacts):
        raise ValueError("missing synthetic producer")
    return runs


def receipts(mapping, status, path):
    artifact = evidence(path)
    for case_id, (layers, tests) in mapping.items():
        outcomes = [status.get(test) for test in tests]
        result = "fail" if "fail" in outcomes else "pass" if all(value == "pass" for value in outcomes) else "unverified"
        for layer in layers.split():
            yield {"caseId": case_id, "layer": layer, "status": result, **artifact, "tests": tests}


def swift_metrics(path):
    rows = []
    with path.open() as stream:
        for line in stream:
            if line.startswith("X03_METRIC "):
                rows.append(json.loads(line.removeprefix("X03_METRIC ")))
    return rows


def matrix_receipts(native_path, dsh_path, tap_path, scenario_path, native_passed):
    artifact = evidence(dsh_path)
    artifact["sourceArtifacts"] = [evidence(path) for path in (native_path, tap_path, scenario_path)]
    scenarios = json.loads(scenario_path.read_text())["scenarios"]
    rows = swift_metrics(native_path) + json.loads(dsh_path.read_text())
    required = {(variant, case["id"]) for variant in ("swift-baseline", "swift-enhanced", "dsh-mcp") for case in scenarios}
    paired = {(row["runtime"], row["scenario"]): row for row in rows}
    if len(rows) != len(paired) or not required.issubset(paired):
        return [{"caseId": "X03", "layer": "sdk_runtime", "status": "unverified", **artifact}]
    runtime_test = r"^ok \d+ - X03 pinned DSH reaches the same read-only search tool for all three scenarios\s*$"
    tap = tap_path.read_text()
    valid_tap = re.search(runtime_test, tap, re.MULTILINE) and all(
        re.search(rf"^# {label} 0\s*$", tap, re.MULTILINE)
        for label in ("fail", "cancelled", "skipped", "todo")
    )
    if not native_passed or not valid_tap:
        return [{"caseId": "X03", "layer": "sdk_runtime", "status": "unverified", **artifact}]
    valid = True
    for case in scenarios:
        for runtime in ("swift-baseline", "swift-enhanced", "dsh-mcp"):
            row = paired[runtime, case["id"]]
            ids = case["expectedBaselineIds"] if runtime == "swift-baseline" else case["expectedIds"]
            valid = valid and row["completed"] and row["candidateIds"] == ids
            valid = valid and row["toolNames"] == ["search_places"] and row["modelCalls"] == 2
            valid = valid and row["toolCalls"] == row["placeProviderCalls"] == 1 and row["costUSD"] == 0
            valid = valid and isinstance(row["firstCardMs"], (int, float)) and row["firstCardMs"] >= 0
            if runtime != "swift-baseline":
                valid = valid and row["correct"] and row["footprintCoverage"] == case.get("coverage")
    return [{"caseId": "X03", "layer": layer, "status": "pass" if valid else "fail", **artifact}
            for layer in ("contract", "model_fixture", "provider_fixture", "sdk_runtime")]


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    for flag in ("go", "native", "native-summary", "native-log", "dsh", "dsh-log", "output", "receipts"):
        parser.add_argument("--" + flag, type=Path, required=True)
    parser.add_argument("--status", type=Path, action="append", required=True)
    args = parser.parse_args()
    identity = source_identity()
    runs = check_producers(args.status, identity, {
        "go": [args.go], "native": [args.native, args.native_summary, args.native_log],
        "dsh": [args.dsh, args.dsh_log],
    })
    summary = json.loads(args.native_summary.read_text())
    if not summary["passedTests"] or summary["failedTests"] or summary["skippedTests"]:
        parser.error("the targeted XCTest plan did not finish with every test passing")
    swift = {}
    for name, outcome in native_status(json.loads(args.native.read_text())):
        if swift.get(name) != "fail":
            swift[name] = outcome
    records = [
        *receipts(GO, go_status(args.go), args.go),
        *receipts(NATIVE, swift, args.native),
        *matrix_receipts(args.native_log, args.dsh, args.dsh_log,
                         DIRECTORY.parents[2] / "apps/agent-worker/x03-scenarios.json",
                         swift.get("testX03PairedSwiftRuntimeScenarios") == "pass"),
    ]
    run = {**identity, "profile": "synthetic", "exitCode": 0,
           "command": [run["command"] for run in runs.values()],
           "records": records, "producerReports": [evidence(path) for path in args.status]}
    cases = json.loads((DIRECTORY / "cases.json").read_text())["cases"]
    scored = evaluate_profile(cases, [run], identity["sourceRevision"], identity["sourceFingerprint"], "synthetic")
    args.receipts.write_text(json.dumps(run, ensure_ascii=False, indent=2) + "\n")
    args.output.write_text(json.dumps(scored, ensure_ascii=False, indent=2) + "\n")
    print(json.dumps(scored["counts"]))
    return 1 if scored["counts"]["fail"] else 2 if scored["counts"]["unverified"] else 0


if __name__ == "__main__":
    raise SystemExit(main())

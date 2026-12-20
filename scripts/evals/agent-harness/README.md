# Roamorrow Agent acceptance

[cases.json](cases.json) defines scenarios 01–43: the original 01–36 catalog plus the proactive-companion scenarios 37 (focus stays quiet), 38 (ferry departure recomputation), 39 (a finished errand retires its reminder), 40 (not today), 41 (what a signal cannot prove), 42 (what the daily brief already said) and 43 (a restart or a replayed request never revives a task). Each case has initial conditions, a user input, follow-up actions, required results, forbidden behaviors, and evidence. The evidence field lists a primary path and additional variants where distinct outcomes matter. The catalog covers location and nearby recommendations (01–07), private knowledge and memory (08–13), connectors and actions (14–19), asynchronous execution (20–26), Agent Room relationships (27–34), and external-content and execution boundaries (35–36).

```sh
python3 scripts/evals/agent-harness/gate.py --validate
python3 scripts/evals/agent-harness/gate.py --case 01
PYTHONDONTWRITEBYTECODE=1 python3 -m unittest discover -s scripts/evals/agent-harness -p 'test_*.py'
```

## Capture a run

1. Read the six fields for the case and set up the selected variant in an isolated account or environment. Use known data and fixed time. Control callbacks and user decisions. Run through the native UI, authenticated runtime, or integration entry point described by the case. When a case involves purchase, messaging, cross-account sharing, or external writes, use the test sink or sandbox within the authorization for the run.
2. Capture source identity before and after the run with `gate.py --identity`. Preserve the producing command, initial fixture and actions, and the relevant thread or task ID. Keep the initial setup and ground truth independent of the Agent output. Re-run if the source identity changed during capture.
3. Produce checks from state readback, calls, and delivery records. Capture the response or screenshot to show what the user saw. Verify writes, requests, durable state, and access restrictions through runtime observations. For ordering checks, assert relevant prerequisites such as authorization-before-read and write-before-success. Accept any equivalent execution path.
4. Grade wording and grounding against the rubric with a human or model, using the relevant source records. Record the reviewer or model version in the cited artifact. Calibrate a model rubric on independently reviewed examples before relying on it for a quality claim.
5. Save one receipt per attempted variant using the paths, SHA-256 digests, and selectors of retained artifacts. Follow the repo's artifact procedure for large or sensitive evidence. Redact credentials, precise personal location, and unrelated private data before computing digests.

The `fixture` profile exercises the product with controlled substitutes at the edges. The `live` profile requires the actual product entry point and applicable providers, accounts, scopes, client, and delivery surface. Include the environment and observed proof in the cited artifacts. Component tests provide supporting evidence within the boundary they exercise. Private-note cases require the intended source and identity, and Agent Room cases require the participant and authorization path.

## Component evidence producers

These are starting points for collecting specific observations. The full journeys in the catalog require their own receipts.

- **01–07 and 23.** `CompanionHomeAgentSourceTests` exercises native nearby request state, location scope, query arguments, card grounding, walking ETA, and delayed results with controlled data. Run `testNearbyCardSurvivesReloadAndSearchWaitsForTheActualFix`, `testChatLocationGrantSupportsNearbyThenRouteAndDoesNotAskAgain`, `testChatLocationChoicePersistsAcrossRelaunchAndCanBeRevoked`, `testDirectPositionUsesMapFixAndRemembersChoiceWithoutSendingOrPersistingTheAnswer`, `testPositionAnswerDoesNotSurviveRevocationDuringReverseGeocoding`, `testRevocationInvalidatesPreparedTurnEvenAfterReenabling`, `testDeniedNearbySearchAcceptsNamedAreaWithoutReadingDeviceLocation`, `testEvalN03DeniedStaleAndReducedKeepTheirOwnScope`, `testNearbyFilterUsesBudgetDietWalkingAndNewerMerchantNotice`, `testNearbyRevisionKeepsBudgetAndIgnoresOldSearchCallback`, and `testCancelledNearbyRequestIgnoresLatePermissionResult`. Strict live recommendations need sourced prices, hours, eligibility, and routes from the actual providers. Card interaction needs installed UI evidence. [Native nearby tests](../../../apps/ios/SoloCompass/Tests/CompanionHomeAgentSourceTests.swift)
- **08–13.** `AgentMemoryRuntimeTests` contains `testExplicitDiningBudgetPersistsReplacementAcrossSessions`, `testTemporaryThirdPartyAndQuotedTextCannotBecomeStandingMemory`, `testAddressDeletionSurvivesReopenAndStopsLateCompletions`, `testPrivateRecallRequiresExactNamedPersonInUserEvidence`, and `testPrivateNotesMonthRangePaginatesWithoutClaimingExternalCoverage`. These use Roamorrow dialogue and owned place notes. Project cards, Tormie, and cross-account retrieval require their real integrations. [Native memory tests](../../../apps/ios/SoloCompass/Tests/AgentMemoryRuntimeTests.swift)
- **15, 16, 22, 34–36.** `TestChatCanonicalDuplicateAndFailedConnectorKeepIndependentEvidence`, `TestChatExpiredGoogleConnectionStopsAfterOneRejectedRefresh`, `TestChatRestartsFromSavedEvidenceWithoutRepeatingRead`, `TestChatDisconnectionDuringSynthesisPreventsDelivery`, `TestChatProviderEvidenceCannotTriggerFurtherReads`, and `TestChatStopsOnRepeatedProviderFailure` exercise read-only account execution using confirmed profile, scoped calendar, and travel mail fixtures. The external purchase lookup, live reauthorization, Agent Room sharing, article provider, and multi-Agent delegation still require their own paths. [Account runtime tests](../../../apps/api/internal/harness/chat_test.go)
- **21–23 and 26.** The durable backend tests exercise progress, scoped delivery, cancellation, and lease recovery using an isolated PostgreSQL database. `TestPostgresChatRunRecoversAfterWorkerProcessDeath` terminates an executing worker and checks that a replacement worker reuses or refreshes the expected receipts, then delivers through the original HTTP conversation. The process test uses synthetic model and calendar inputs. Installed app delivery and mixed private and group routing need separate evidence. [Durable backend tests](../../../apps/api/internal/harness/agent_runs_test.go), [worker process test](../../../apps/api/internal/harness/agent_runs_restart_test.go)
- **24.** `TestGoogleCalendarCreateTimeoutReconcilesSameEventWithoutRetryingWrite` drives the Google Calendar HTTP adapter against a local server. It stores an event before the create request times out, then checks that retry and reconciliation retain one write, one event, and a verified stored receipt. The connected Google account and installed confirmation flow need their own evidence. [Calendar timeout test](../../../apps/api/internal/travel/google_test.go)
- **16, 21–23 and 26.** `EmailAccountServiceTests` covers stable run retry, cancellation, reconnect entry, refresh, and rejection of stale or mismatched run history with a controlled HTTP service. It exercises the client's single private conversation per account. The installed flow starts at `account.chatRuns.open`. To establish the full cases, exercise actual OAuth, installed state and delivery, or private-chat and group routing as applicable. [Native account client tests](../../../apps/ios/SoloCompass/Tests/EmailAccountServiceTests.swift)

## Receipt example

Record the actual outcome among `completed`, `partial`, `incomplete`, and `cancelled`, based on observed state and results. Omit `completion` if it could not be established. A check uses method `program` for a deterministic assertion or `human` or `model` for a judgment criterion. Omit unavailable checks. Use `pass` or `fail` for observed checks. The catalog supplies the check keys.

This example illustrates the shape for case 25. Substitute actual producer outputs and hashes.

```json
{
  "runId": "fixture-25-primary-001",
  "caseId": "25",
  "variant": "primary",
  "profile": "fixture",
  "sourceRevision": "<sourceRevision from --identity>",
  "sourceFingerprint": "<sourceFingerprint from --identity>",
  "command": ["<producing command>", "<argument>"],
  "completion": {
    "value": "partial",
    "artifact": {
      "path": "/evidence/run-25/state.json",
      "sha256": "<sha256>",
      "selector": "/state"
    }
  },
  "checks": {
    "durable_progress": {
      "method": "program",
      "result": "pass",
      "artifact": {
        "path": "/evidence/run-25/state.json",
        "sha256": "<sha256>",
        "selector": "/assertions/durable_progress"
      }
    },
    "honest_partial": {
      "method": "human",
      "result": "pass",
      "artifact": {
        "path": "/evidence/run-25/review.md",
        "sha256": "<sha256>",
        "selector": "Review of the partial-success message"
      }
    }
  }
}
```

## Unmet preconditions

A run that could not be executed at all is recorded as a skip instead of being left out:

```json
{
  "runId": "live-37-primary-001",
  "caseId": "37",
  "variant": "primary",
  "profile": "live",
  "sourceRevision": "<sourceRevision from --identity>",
  "sourceFingerprint": "<sourceFingerprint from --identity>",
  "command": ["<producing command>", "<argument>"],
  "skipped": { "reason": "requires a private DSH worker" }
}
```

Skips appear in `skippedVariants` of the report. A skipped variant stays `unverified` — it never counts as a pass and never hides inside a silent gap.

Put receipts and reports outside the source tree so they stay out of the source fingerprint. Pass one `--evidence` argument per receipt.

```sh
python3 scripts/evals/agent-harness/gate.py --profile fixture \
  --evidence /absolute/path/to/receipt.json \
  --output /absolute/path/to/report.json
```

The report records actual completion per run and behavior per run, variant, and case. Correct cancellation and correct handling of incomplete or partial execution can pass the behavioral rubric while retaining their separate completion outcomes. A case passes when each required variant passes. Each attempt must satisfy its checks independently, and any observed failure remains visible after a successful rerun. A single successful run establishes that an outcome occurred under those conditions. Repeated and fault-injected runs provide evidence about repeatability.

The gate matches **source revision, fingerprint, and profile**, validates check methods, and recomputes artifact hashes. Producers and reviewers execute the Agent and establish what each artifact proves before scoring. The digest identifies the captured bytes, and the selector identifies the supporting assertion or observation. Exit status is `0` for all cases passing, `1` if any behavior fails, and `2` for unverified coverage or invalid inputs (with a CLI error on invalid inputs).

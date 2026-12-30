# CI Test Matrix — Phase 2 + Phase 3 (#290 / #390)

Owner: infra
Target CI: `.github/workflows/ios-ci.yml` (`macos-latest`) and
`.github/workflows/ci.yml` (`ubuntu-latest`).

## Simulator policy and dependency gates

Native long-history CI retains its existing pass/fail assertions. If XCTest
reports that the app event loop never became idle, a CI-only diagnostic helper
captures one bounded stack sample of the selected Simulator's application.
The helper checks the process path and records no message text or memory dump;
the step always stops its owned watcher when testing ends. This diagnostic does
not turn a timeout or failed UI assertion into a passing result.

The macOS host audio regression compiles the shipping Debug `CompanionAudioSession`
controller with an inert audio-framework boundary. It checks that idle cleanup
never initializes system audio, recording and playback release only their own
successfully activated sessions, and failed activation/creation/cleanup preserve
the ownership rules. Apple's legacy `isBusy` deactivation result means the session
is already inactive, so only unknown failures retain retry ownership; the check
also distinguishes an unrelated error domain with the same code. See
[Apple's deactivation documentation](<https://developer.apple.com/documentation/avfaudio/avaudiosession/setactive(_:options:)>).
The host check never requests microphone access or plays audio. The
existing complete-App long-history, keyboard, send and navigation UI gates remain
required separately.

The owned native-device trace also retains Debug-only audio lifecycle markers
with recording/playing/paused/ownership booleans. It never records attachment
identities, audio, transcripts, message text or location.

Latest-layout ownership is a separate observable projection. On iOS 18+, the
active conversation uses the native `.sizeChanges` bottom anchor only while
idle and following latest. A native container-size change queues recovery when
the tail is outside the viewport and the active, idle timeline follows latest.
Initial measurements, same-size/offset-only updates, hidden pages, gestures and history do not dispatch;
an ignored size cache leaves the parent lazy list unsubscribed. Keyboard completion
reasserts latest only when the tail has not been confirmed visible. The surrounding
SwiftUI frame remains the legacy sizing source and modern progress cache. History
restoration and explicit send/latest actions keep their command semantics; iOS 17
retains the legacy fallback. On iOS, leaving chat removes the timeline from
layout. Returning reconstructs it from the saved reading position while the
composer keeps its own lifecycle across tabs.
Modern near-tail readback also requires a finite, nonempty viewport to overlap
the reported content, so an entire window beyond EOF cannot resume following.
Latest semantic requests retain the stable footer ID; saved history retains its
own row ID. The default `Never` ID type avoids duplicating automatic row-ID
readback in this command binding. A host check copies the shipping initializer,
execution context and adapter into real SwiftUI value/queue tests, including
initial latest, history, cancellation and hidden-page behavior. This validates
position semantics, not rendered keyboard/lazy layout. See
[Apple's ScrollPosition contract](https://developer.apple.com/documentation/swiftui/scrollposition).
The native position binding also follows the active page's lifetime. When a
sheet or desktop tab leaves the timeline mounted but inactive, the layout
receives a constant neutral position and cannot write native
readback into the stored target. A noncancelled inactive task clears old private
state; returning to chat restores the saved checkpoint through the existing
queue. This preserves the modifier and content identity for mounted timelines. Active history keeps
its persistent ID across later size changes. Host binding/queue tests also cover
a cancelled inactive task arriving after a newer active position.
Host and XCTest checks cover gesture release before control visibility changes,
geometry-only readback, history ownership and pending explicit requests. The
original native 5,000-message keyboard/navigation cases remain the acceptance
gate after removing the temporary geometry discovery probe. See
[Apple's sizing-anchor role](https://developer.apple.com/documentation/swiftui/scrollanchorrole/sizechanges).

| Workflow/job                     | Required checks                                                                                                                                          |
| -------------------------------- | -------------------------------------------------------------------------------------------------------------------------------------------------------- |
| `ci.yml` / build (Linux)         | Portable `scripts/ios/test_local_policy.py` suite, explicit skips for macOS-only tests, and `bash -n` for all five simulator entrypoint/library scripts. |
| `ios-ci.yml` / SwiftLint (macOS) | Full fake-tool simulator policy suite; any skipped test fails this step.                                                                                 |
| `ci.yml` / build (Linux)         | `pnpm security:patch-check` against real Tailwind dependency paths before `pnpm audit --audit-level=low`.                                                |
| `ci.yml` / build (Linux)         | Dependency floors and Zod/fast-uri/Undici regressions, plus `security:browser` against the real DOMPurify dependency in Chromium.                        |

The policy suite uses fake subprocess tools and never runs a real Simulator.
It verifies script behavior, not app/UI acceptance. See
[local iOS testing](development/ios-testing.md) and
[dependency security gates](development/dependency-security.md).

## Suites CI must run

Every landed test file in `apps/ios/SoloCompass/Tests/` runs by
default under the SoloCompassTests target. This document freezes the
critical subset that MUST stay green — CI blocks a merge if any of
them regresses.

`EmailAccountServiceTests.swift` is included in that full target and in the
focused `AccountRegressionTests` target. Account onboarding UI tests live under
`docs/qa/harness-ios-20261024/` and require the additional `AccountAcceptance`
scheme. After the full `SoloCompass` unit suite, iOS CI runs just the
`AccountOnboardingUITests` class on the same selected device and uploads its
result bundle. Real account/provider acceptance remains separate from these
invalid-email, guest and password-entry UI checks and is recorded in the
[Harness acceptance record](qa/harness-ios-20261024/README.md).

### Phase 1 baseline (must stay 70+/70+)

- `V1_9SchemaRecordsTests` — SwiftData schema V1_9 CRUD + coord codec
- `VisitTrackingServiceTests` — 7 cases
- `TasteUpdateServiceTests` — 10 cases
- `GenerateTasteProfileTests` — 14 cases
- `ArchiveViewModelTests` — 8 cases
- `ArchiveSnapshotTests` — 2 cases
- `VisitedMarkerStateTests` — 6 cases
- `LiveActivityServiceTests` — 6 cases
- `MarkerStatePerformanceTest` — identical marker outputs and ≥40% lower cached
  p95 amortized per-pass latency, using 100 paired batches of 100 full
  100-marker passes for each path.

### Phase 2 P2.0 (must stay green)

- `MemoryDigestServiceTests` — 15 cases

### V-next skeleton (Phase 2/3 code-scope)

- `V_NEXT_ServiceSkeletonTests` — 10 cases covering:
  - Omen determinism per day + differs across days
  - Music playlist determinism
  - Brag counts + headline determinism
  - Monthly insight month bucketing
  - Book weekly chapter aggregation
  - Analytics buffer opt-out
  - Capsule bury / ripe / markOpened
  - Nudge daily budget limit

## Local pre-push check

Because Phase 2 was landed without a local `xcodebuild test` run,
the first CI cycle after this branch merges is expected to surface
any type/API drift. Playbook if red:

1. Read the CI log for the exact file:line diagnostic.
2. Fix the symbol reference. `SourceKit` "cannot find type" errors
   in the branch's editor context are index-freshness, not compile
   errors — but real compile errors from CI use a different message
   ("cannot find in scope of module").
3. Re-run `xcodegen` only if the fix required a file rename or
   move; simple edits do not need it.

## Coverage floor

Phase 2 + Phase 3 code-scope files should hit ≥ 60% line coverage
via the tests above. Below floor blocks the PR — file a coverage
follow-up before merging.

## Simulator activity coverage

The iOS unit test step signs the simulator host ad hoc so ActivityKit can
create a token-backed reminder with the app’s Debug entitlements.
`LiveActivityServiceTests` exercises pinning, rescheduling, replacement and
dismissal. This uses no distribution certificate or provisioning profile.

## Non-covered by design

- Real StoreKit purchase flow (unit tests can't hit
  `Product.purchase()`).
- Real MusicKit playlist creation.
- Real UNUserNotificationCenter delivery (only scheduling assertions).
- Live Activity push delivery and lock-screen presentation still need manual
  verification on a physical device.

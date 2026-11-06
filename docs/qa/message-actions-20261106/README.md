# GET-415 verification record

Status: implementation published for review; native runtime acceptance pending. This record will be updated after the queued tests finish.

Changes: automatic inline voice transcription with original playback and original-file access; per-visible-bubble native context menu/preview, copy and exact quote; local emoji toggle/persistence; left swipe reveals quote, full swipe quotes, short/right swipe cancels. English/Chinese and accessibility actions included.

Passed on the Mac host:

- Production Store/runtime/timeline/persistence host: 175 checks, 0 failures, including async admission cancellation, non-cooperative stale speech after retry/clear, duplicate results, legacy hearts, per-part reactions, quote round-trip and write rollback.
- Production audio controller with inert framework boundary: 25 checks, 0 failures.
- iOS 17 arm64 Simulator target typecheck: production message/media views/services and isolated fixture; no claim of iOS 17 runtime execution.
- Localization keys, hardcoded English audit, Chinese punctuation audit, both .strings plists, Swift parse and diff whitespace checks.
- Independent review: found and fixed admission cancellation, model invocation after failed recognition, repeated automatic retry, row/store retry race, and removed original-audio entry. No unresolved P0/P1 in the reviewed code.

Pending: full application build-for-testing and 16 production-view XCUITests, serialized on the allowlisted Primary iPhone. Other projects' active lock/session is protected. Project definition and reproduction instructions are in [fixture-notes.md](fixture-notes.md).

Hosted CI currently cannot start: GitHub reports an account Actions budget restriction. This is not a source/test failure, and does not satisfy merge gates. PRs must remain unmerged until applicable latest-commit checks pass.

Not claimed: real microphone/Speech recognition, paired physical-device behavior, actual VoiceOver or Reduce Motion settings, iOS 17 runtime layout, TestFlight/production release, or real-account service acceptance. Injected ASR and synthetic WAV tests are bounded UI/lifecycle evidence only.

Local artifact while tests run: /private/tmp/ai-test-roamorrow-get-414-415.TVLzns. Formal receipts/screenshots will be preserved before rebuildable artifact cleanup.

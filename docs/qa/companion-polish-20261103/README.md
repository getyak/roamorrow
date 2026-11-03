# GET-373 native companion polish

[Issue GET-373](https://linear.app/getyak/issue/GET-373/simplify-the-companion-header-map-controls-and-photo-attachments) · [PR #701](https://github.com/getyak/roamorrow/pull/701)

The header combines the bundled transparent portrait and editable name in a glass capsule (empty-name default RAM). City selection stays on the map. Nearby/saved share one compact switch; categories open on demand. User map motion hides secondary chrome, preserving itinerary navigation, then restores it after one second. Ordinary nearby panning follows the visible local collection without changing the trip city or launching a provider request. Message results retain their IDs until explicitly released with **Results ×**.

The attachment menu combines native actions and up to 12 authorized recent photos. Opening it does not request Photos access. Explicit access supports full/limited libraries; the native PhotosPicker remains available for denied access. Thumbnail requests are local and bounded; selecting a photo reads its original, retains the existing size limit, stages it without sending, and cancels pending PhotoKit work on dismissal.

## Final local evidence

Primary iPhone, iPhone 17 Pro / iOS 26.5, serialized through `dev-ios-session`:

- **58 native unit tests passed, 0 failures, 0 skips** (`AcceptedUnitTests.xcresult`). Identity persistence/default, photo authorization policy/cancellation races, media/draft continuity and map browsing scopes.
- **4 navigation UI tests passed, 0 failures, 0 skips** (`AcceptedNavigationUI.xcresult`). Identity edit/cancel/restart/large text, actual map gestures/control restoration, filters reopening, attachment actions and unsent draft continuity across four destinations.
- **2 Photos UI tests passed, 0 failures, 0 skips** (`FinalPhotosUI.xcresult`, `FinalPhotosDeniedUI.xcresult`). Explicit system full-access consent, real recent-photo preview/selection into the existing draft without sending, explicit denial and continued system-picker availability.
- **1 cleanup UI test passed** (`PhotoCleanupDelete.xcresult`). The single task-created PNG was identified by its unique filename in Photos and moved to Recently Deleted. A read-only database receipt confirms its trashed state; all other photos were preserved. The temporary cleanup method is archived locally and is not part of the committed test suite.
- Host identity checks and photo callback/cancellation races passed with complete concurrency checking and warnings as errors. Localization keys, duplicate keys, plist syntax, hardcoded text and Chinese punctuation checks passed.
- Independent review covered the final identity, map scope/hit regions, keyboard dismissal, PhotoKit permissions and cancellation changes; no remaining confirmed P0/P1/P2 findings.

Local execution uses an ad-hoc signed **separate** `com.solocompass.get373` app copy and copied xctestruns. Each final installation is explicit; installed app and test-bundle SHA-256 values are checked against build products. The ordinary installed app/data were preserved. The fixture draft and task photo are clearly labeled; no login, AI request, booking or external message is part of acceptance.

Limited-library permission policy is covered by unit tests and native PhotoKit filtering. A separate OS limited-selection interaction, an empty physical library, real-device behavior and Apple processing were not executed. The source supports these states; they are not reported as native passes.

## Investigation and corrections

- The first unit selection passed 57 tests and failed one new saved-area expectation. The expectation incorrectly assumed a named-city boundary; it was corrected to the existing **current area** semantics. The complete 58-test selection passed afterward.
- Independent review caught a scope regression caused by removing manual refresh. User viewport adoption plus **Results ×** repaired it. Four model cases cover user/programmatic movement, retained answer IDs and saved scopes.
- Earlier UI probes reused an old same-version QA app. Those results were superseded by explicit installation and hash-verified runs. Final local thumbnail callbacks returned real images with no cloud fetch or errors; diagnostic logging was removed.
- The new filter button initially lacked a full hit region. Actual taps produced no action; adding its 44pt content shape enabled actions and the reopen regression passed. Categories have an explicit 44pt scroll height (72pt for accessibility text), and reopening a collapsed panel shows them immediately. Duplicate camera callbacks are not treated as new movement.
- An intermediate continuity test failed only while restoring a draft it had overwritten to create a marker. The test now preserves an existing nonempty draft, still focuses/dismisses editing and checks exact content across every destination; empty fixtures retain the prior typing path. Dismissal requests clear the local keyboard-visible state while system notifications remain authoritative for subsequent changes. This does not claim a general repair for every pre-existing native text-selection or long-history timing issue.
- Two optional synthetic-photo preparation attempts stalled inside the test runner's Photos authorization and were not counted as app passes. One labeled image was later found and removed through the explicit ownership-checked Photos UI cleanup above. The committed Photos permission suite performs no library writes.

## Remote gates

The PR is **not merged or released**. GitHub Actions reported that jobs did not start because recent account payments failed or a spending limit must be increased; the inspected job had no steps. [iOS CI failure](https://github.com/getyak/roamorrow/actions/runs/41607190050). The Vercel status separately points to private-organization repository / Hobby-plan eligibility. No paid plan, trust setting or branch gate was changed. Linear remains In Progress with `need human`.

## Screenshots

- [Combined identity](screenshots/identity.png)
- [Actual map gesture with secondary chrome hidden](screenshots/map-during-pan.png)
- [Attachment actions before library access](screenshots/attachments-before-access.png)
- [A selected task photo remains in the unsent draft](screenshots/selected-photo-draft.png)

`PhotoAttachmentUITests.swift` is an opt-in local suite requiring the isolated QA app ID. Reset Photos consent for that app before each case; tests answer only the expected Photos prompt. The regular `V4NavigationUITests` file contains the two new CI interaction cases.

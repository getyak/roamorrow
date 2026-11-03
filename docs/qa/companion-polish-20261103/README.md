# GET-373 native companion polish

Issue: [GET-373](https://linear.app/getyak/issue/GET-373/simplify-the-companion-header-map-controls-and-photo-attachments).

The header combines the bundled transparent portrait and editable name in a glass capsule (empty-name default RAM). City selection stays on the map. Nearby/saved share one compact switch; categories open on demand. User map motion hides secondary chrome, preserving itinerary navigation, then restores it after one second. Ordinary nearby panning follows the visible local collection without changing the trip city or launching a provider request. Message results retain their IDs until explicitly released with **Results ×**.

The attachment menu combines native actions and up to 12 authorized recent photos. Opening it does not request Photos access. Explicit access supports full/limited libraries; the native PhotosPicker remains available for denied access. Thumbnail requests are local and bounded; selecting a photo reads its original, retains the existing size limit, stages it without sending, and cancels pending PhotoKit work on dismissal.

## Verification

- Host identity checks: legacy/future decode, normalization, four styles and RAM fallback passed. Default-name assertion was observed failing before implementation.
- Host PhotoKit callback bridge: duplicate callbacks and cancellation before/after request-ID delivery passed with complete concurrency checking and warnings as errors.
- Focused native XCTest: **58 passed, 0 failures, 0 skips**. Initial run: 57 passed and one newly added saved-area expectation failed; the expectation was corrected to the existing **current area** behavior and the full affected selection passed. Product behavior was not changed to satisfy the mistaken city expectation.
- Native UI: **4 passed, 0 failures, 0 skips**. Real name/style edit, cancel and restart, largest Dynamic Type header, map drag/control recovery, four destination/draft continuity and attachment action layout. Video frame inspected during the actual gesture shows secondary overlays hidden.
- English/Chinese localization keys, duplicate keys, property lists, hardcoded text and Chinese punctuation checks passed.
- Independent review found a scope regression when removing manual refresh. Local viewport adoption plus explicit **Results ×** fixed it; four model regressions cover user/programmatic movement, message results and saved scope. No further confirmed blocking static findings.

Local execution uses the existing Primary iPhone through `dev-ios-session`, ad-hoc signs a separate `com.solocompass.get373` app copy and points a copied xctestrun at it. The ordinary installed app/data are preserved. Test snapshots and screenshots visibly contain an isolated fixture draft. No account login, model request, booking or external message is part of these checks.

Two optional photo-fixture attempts did not complete and are not counted as app passes. A captured runner stack showed a wait inside Photos privacy authorization while preparing the synthetic image; no photo-selection interaction ran in those attempts. Shared-library fixture writing was removed. Separate read-only authorized/denied UI checks are recorded below when complete. Full hosted CI and TestFlight remain separate gates. Local native evidence does not establish physical-device behavior or Apple processing.

## Screenshots

- [Combined identity](screenshots/identity.png)
- [Actual map gesture with secondary chrome hidden](screenshots/map-during-pan.png)
- [Attachment actions before library access](screenshots/attachments-before-access.png)

`PhotoAttachmentUITests.swift` is an opt-in local suite requiring the isolated QA app ID. Grant or revoke Photos only for the separate QA app before each permission-state case. This suite never creates, deletes or uploads a photo. When the authorized library contains an image, it verifies real selection into the existing draft; otherwise it explicitly verifies the empty-library state. Existing `V4NavigationUITests` contains the two new ordinary CI interaction cases.

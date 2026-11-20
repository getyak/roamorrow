# 2026-10-08 UI Cleanup Audit — obsolete design sources & unused Shared UI

> Historical snapshot: this document records the 2026-10-08 task and its checks, not current release acceptance. On 2026-11-06, GET-414 restores only the still-missing token/helper cleanup and design provenance documents. AGENTS.md, BilingualCityRow and generated Xcode project changes are excluded. Fresh checks: no production/widget callers of removed helpers; both changed Swift files pass iOS 17 Simulator `swiftc -typecheck`. Hosted CI is blocked by the account Actions budget. Current explicit user instructions take precedence over this historical design policy.

> Scope: this batch is a **source-grounded cleanup only**. All UI behavior and
> currently shipped colors / layout / materials are unchanged (the current
> TestFlight screen capture is not yet verified). Design source policy:
> [`README.md`](README.md).

- **Baseline**: frozen worktree at `f5bf71e956750351a432d4e7c5d0c640812472a7`.
- **Release context**: candidate v0.1.305 → `02be5314ab06d7c6219a7d3e4c995ec8e7a56390`,
  build 1570; installed version awaiting user confirmation.
- **Files changed**: `apps/ios/SoloCompass/Views/Shared/CompareTokens.swift`,
  `apps/ios/SoloCompass/Views/Shared/DesignTokens.swift`,
  `docs/design/README.md`, `docs/design/2026-10-08-ui-cleanup-audit.md`,
  `docs/DESIGN_HANDOFF_AUDIT.md` (notice + prose fix only),
  `docs/EVAL_REPORT.md` (notice + prose fix only),
  `AGENTS.md` (source policy), deleted `Views/Shared/BilingualCityRow.swift`,
  regenerated `SoloCompass.xcodeproj/project.pbxproj` (4 obsolete registrations removed).

## 1. Removed symbols and the evidence for removal

A symbol was removed only when zero references were found in **all** of:
`apps/**/*.swift` (app target, `SoloCompassWidgets`, `SoloCompassTests`),
`packages/**`, `scripts/**` (including `check-swift-parity.ts`-style dynamic
lookups), `.strings`/`.json` resources, and a bare-identifier full-repo string
scan (to catch dynamic/string lookup). No removal touches a call site, a color
value in use, a test, or a resource.

| Symbol                                    | File                               | Evidence                                                                                                                                         | Why safe                                                                                                                                                                                                              |
| ----------------------------------------- | ---------------------------------- | ------------------------------------------------------------------------------------------------------------------------------------------------ | --------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| `CT.scrimModal`                           | `Views/Shared/CompareTokens.swift` | `grep -rn "scrimModal" apps/ packages/ scripts/` → definition line only                                                                          | Unreferenced `Color` constant; nothing renders it                                                                                                                                                                     |
| `CT.washLight`                            | same                               | `grep -rn "washLight"` → definition line only                                                                                                    | same                                                                                                                                                                                                                  |
| `CT.washCapsule`                          | same                               | `grep -rn "washCapsule"` → definition line only                                                                                                  | same                                                                                                                                                                                                                  |
| `CT.display(_:_:)`                        | same                               | `grep -rn "CT.display"` → comment text only (0 call sites)                                                                                       | Unused font factory; live font factories `CT.body` (ComplianceBanner.swift:77/81) and `CT.mono` (ComplianceBanner.swift:79, TrustBadge.swift:66) kept                                                                 |
| `CT.displayRounded(_:_:)`                 | same                               | `grep -rn "displayRounded"` → definition + its own comment only                                                                                  | Unused font factory                                                                                                                                                                                                   |
| `View.ctCornerRadius(_:)`                 | `Views/Shared/DesignTokens.swift`  | `grep -rn "ctCornerRadius"` → definition only                                                                                                    | Unused modifier; its backing `Radius.shape` **kept** (6 live call sites: ExperienceCardView.swift:913, SkeletonView.swift:119, SoloEmptyState.swift:44, NearbyExperienceRow.swift:155/246, PeekSummaryCard.swift:100) |
| `Text.heroTracking(size:content:)`        | same                               | `grep -rn "heroTracking"` → definition + comment only                                                                                            | Unused modifier (audit font-03 was never adopted)                                                                                                                                                                     |
| private `containsCJK(_:)` (free function) | same                               | only consumer was `heroTracking`; `grep -rn "containsCJK"` now matches only the unrelated **local constant** in `Services/TurnPlanner.swift:118` | Follows its only caller                                                                                                                                                                                               |

Notes:

- The deleted `scrimModal`/`washLight`/`washCapsule` carried an old audit (H10)
  note "keep these tokens available for new surfaces". That speculative reserve
  is superseded by the Figma-source policy: new visual tokens use the concrete Figma design and token/state mapping
  for the authorized task (`README.md`), not a local
  reserve with zero adopters. The in-file comment records the removal.
- The commented H10 rationale for keeping literal
  `Color.black/.white.opacity()` on intentionally-dark surfaces (chat AI bubble,
  share-card hero, mic, marker fallback) is preserved.

## 2. Retained candidates (looks removable, but kept — with reasons)

| Candidate                                                                                                                                                                                                                                   | Evidence                                                                                                                                | Why retained                                                                                                |
| ------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- | --------------------------------------------------------------------------------------------------------------------------------------- | ----------------------------------------------------------------------------------------------------------- |
| `city.distanceAway` / `city.distanceAway.mi` / `city.distanceUnknown` localization keys                                                                                                                                                     | used by the two live pickers above                                                                                                      | Localization must stay intact; keys are shared, not orphaned                                                |
| `CT.scrimSoft` / `CT.scrimShadow`                                                                                                                                                                                                           | 2 + 5 live call sites (TodayContainer.swift:113/213, ComplianceBanner.swift:53, BaseCard.swift:63, CompassMapView.swift:4478/4585/4755) | In use                                                                                                      |
| All other `CT` colors incl. low-traffic ones (`toneOpen`×1, `eventLimitedSoft`×1, `heatmapHi/Mid/Low/Empty`×1 each, `borderAdaptive`×1)                                                                                                     | ≥1 real call site each                                                                                                                  | "Feature flag off ≠ obsolete"; a single live call site keeps it                                             |
| `GlassTier` + `glassSurface(...)`                                                                                                                                                                                                           | `WorkspaceDock.swift:34`, `DiscoverWorkspaceView.swift:207` use `.glassSurface(.control, …)` (implicit `GlassTier` member)              | In use; also carries the iOS 26 gate, **iOS 17 material fallback**, and **Reduce Transparency** opaque swap |
| `Elevation` / `.elevation(...)`                                                                                                                                                                                                             | `ConversationPanel.swift:106` (`Elevation.sheet`), `MeSheet.swift:568` (`.elevation(.card)`)                                            | In use                                                                                                      |
| `Space` (37 refs) / `Radius` (52) / `Motion` (14) / `ctBody` (90) / `ctDisplay` (40) / `ctMono` (46)                                                                                                                                        | live call sites                                                                                                                         | In use; Dynamic Type scaling lives here — accessibility-relevant                                            |
| Adaptive tokens (`cardAdaptive`, `sheetAdaptive`, `textPrimaryAdaptive`, `textMutedAdaptive`, `borderAdaptive`, `pageAdaptive`)                                                                                                             | 1–15 call sites each                                                                                                                    | In use; dark-mode behavior lives here                                                                       |
| File-private helpers whose only references are in their own file (e.g. `ChatStateModifier`'s state modifiers, `SoloMascotView` shapes, `FavoritesListView` subviews, `SoloScoreBadge.SoloScorePopoverContent`, `SkeletonView.SkeletonLine`) | referenced within the defining file                                                                                                     | Live implementation details, not dead code                                                                  |
| `LiveActivityLockScreenPreview.swift`, `ToolRouterContractPreview.swift`                                                                                                                                                                    | reachable from `Views/Archive/ArchiveView.swift:234,236`                                                                                | Dev/preview surfaces wired into the Archive screen — not unused                                             |
| `SoloCompassTips` / `FilterBarTip`                                                                                                                                                                                                          | `SoloCompassApp.swift:308`, `FilterBarView.swift:309`                                                                                   | In use                                                                                                      |

## 3. Obsolete design sources — inventory

| Source                                                                                                        | Status after this batch                                                                                                                                                                                                                                            |
| ------------------------------------------------------------------------------------------------------------- | ------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------ |
| `docs/DESIGN_HANDOFF_AUDIT.md` (HTML `SoloCompass.html` handoff audit, claims "设计原型为真值")               | **Retired as historical record**: top notice added, authority claim rewritten ("SwiftUI 实现为当前真值"), facts preserved verbatim                                                                                                                                 |
| `docs/EVAL_REPORT.md` (2026-05 evaluation, claims CompareCanvas "设计稿 ground truth / 权威来源")             | **Retired as historical record**: top notice added, §5 methodology claim rewritten to historical framing, facts preserved verbatim                                                                                                                                 |
| Legacy HTML bundles `CompareCanvas.html` / `SoloCompass.html` + `styles.css`/`route.jsx`/… (claude.ai/design) | External, never in-repo. Provenance for `CT` values only; **no authority**. In-file comments in `CompareTokens.swift` reframed from "lifted verbatim from … handoff" to "implementation mapping pending approved Figma handoff"                                    |
| Figma file `6kgoI04LJ1gbF5WWHNCNZF`                                                                           | **Draft** (conceptual flow, not TestFlight fidelity). Explicitly marked as a non-fidelity draft in `README.md`; must not be applied to production                                                                                                                  |
| `docs/design/{chat-experience-upgrade,conversation-workspace,route-map-share-card,ux-journey-refinement}.md`  | Retained (implementation plans/decisions). Out of this batch's edit scope; inventoried here. None claims old-HTML authority (`chat-experience-upgrade.md` self-describes as source of truth for its own interface contract — a code contract, not a visual source) |
| `apps/ios/UI_AUDIT_2026-06-07.md`, `apps/ios/UI_POLISH_REVIEW.md`, `apps/ios/rubric_evidence/`                | Retained; out of edit scope; inventoried here as design-audit evidence to reconcile during the Figma handoff                                                                                                                                                       |
| Repo-wide scan for remaining "prototype/HTML is authoritative" prose                                          | Only the two retired docs contained it (`docs/DESIGN_HANDOFF_AUDIT.md:5`, `docs/EVAL_REPORT.md:162`); both fixed in-scope. `docs/PRIVACY.md`'s "Ground truth lives here" refers to the privacy policy itself — unrelated, untouched                                |

## 4. Worker checks actually run (parent checks in §8)

| Check                                                                                      | Command                                                                                                                                                     | Result                                                                          |
| ------------------------------------------------------------------------------------------ | ----------------------------------------------------------------------------------------------------------------------------------------------------------- | ------------------------------------------------------------------------------- |
| Swift syntax parse — changed files                                                         | `xcrun swiftc -parse apps/ios/SoloCompass/Views/Shared/CompareTokens.swift` and `…/DesignTokens.swift`                                                      | PASS (both)                                                                     |
| Residual reference scan for every removed symbol                                           | `grep -rn "scrimModal\|washLight\|washCapsule\|displayRounded\|ctCornerRadius\|heroTracking\|containsCJK\|CT.display" apps/ packages/ scripts/`             | PASS — no dangling references (only the unrelated `TurnPlanner` local constant) |
| Zero-reference evidence for removals (full-repo string scan incl. tests/widgets/resources) | `grep -rn <symbol> . --exclude-dir=node_modules --exclude-dir=.git` per symbol                                                                              | PASS — definitions only                                                         |
| Shared-wide dead-symbol inventory                                                          | Python scan: every `struct/class/enum/protocol` and `static let/var` in `Views/Shared/*.swift` counted across `apps/**/*.swift` excluding the defining file | PASS — results feed §1/§2 above                                                 |
| Whitespace sanity                                                                          | `git diff --check`                                                                                                                                          | PASS                                                                            |
| Deliverable presence                                                                       | `python3 -c "…assert docs/design/README.md and docs/design/2026-10-08-ui-cleanup-audit.md exist…"`                                                          | PASS                                                                            |

## 5. Worker checks NOT run (parent checks supersede these in §8)

| Check                                                                                                         | Reason                                                                                                                                                                                                                              |
| ------------------------------------------------------------------------------------------------------------- | ----------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| `xcodebuild build` / `xcodebuild test` / any simulator or UI capture                                          | Forbidden for this batch (parent preflight: heavy resource pressure, no simulator). Visual verification pending                                                                                                                     |
| `xcodegen`                                                                                                    | Would rewrite `SoloCompass.xcodeproj` — out of scope by contract                                                                                                                                                                    |
| `pnpm typecheck` / `pnpm test` / `pnpm parity:check` / `pnpm localization:check` / shell string-check scripts | `node_modules` not installed in the worktree; installing the full workspace is disproportionate for a Swift-comment + dead-symbol + docs change (no TS, schema, or `.strings` file was touched — confirmed none appear in the diff) |
| Any Figma read/write                                                                                          | No Figma writes performed or authorized; the file is Draft                                                                                                                                                                          |

## 6. Pending / unresolved

1. **True UI capture**: verified TestFlight (v0.1.305 / build 1570, pending user
   confirmation of the installed version) screen capture is **not yet done**.
   For that historical Figma reconstruction task only (not a new approval gate for currently authorized work): until it is, no AS-IS reconstruction exists and no visual change ships.
2. **Figma visual baseline**: no verified fidelity reconstruction exists yet.
   The conceptual file remains Draft; existing user instructions and authorization
   remain valid and require no repeated per-node confirmation.
3. **`BilingualCityRow.swift` removal resolved by parent review** — see §8.
   The stale file and its four generated-project registrations are now removed.
4. **Out-of-scope prose**: `apps/ios/UI_AUDIT_2026-06-07.md` /
   `UI_POLISH_REVIEW.md` / `rubric_evidence/` and the four other
   `docs/design/*.md` files may still describe legacy handoff aesthetics; they
   were inventoried but not edited (outside the change contract).

## 7. Limitations of this audit (explicit non-claim)

This batch does **not** claim that all obsolete code has been cleaned:

- this batch only removes the demonstrated unused component and Shared helpers,
  not every private function in the entire app,
- "zero references" was proven by static text search across Swift/TS/shell/
  JSON/strings; it cannot rule out references constructed at runtime from
  obfuscated strings (none known; no such lookup pattern exists in the app),
- unused members of live types deeper than `static let/var` (e.g. dead private
  `func`s inside otherwise-used views outside `Views/Shared/`) were out of
  scope and were not exhaustively swept,
- no runtime/visual verification was possible in this batch.

## 8. Parent review and completed cleanup

The worker audit above describes its initial scope. Parent review extended the batch after that checkpoint:

- Removed the unused `Views/Shared/BilingualCityRow.swift` (55 lines). Its only Swift use was its own preview; production pickers and their shared localization keys remain intact.
- Regenerated with `dev-ios-session run -- xcodegen generate --spec project.yml` in `apps/ios`: PASS. The generated project diff contains exactly four removed `BilingualCityRow.swift` registrations and no additions or other project changes.
- Added the Figma source policy to `AGENTS.md` and corrected the source README: verified TestFlight captures define AS-IS; editable Figma reconstruction and TO-BE are separate. User instructions and existing authorization continue to apply; this is not a new approval gate.
- Targeted **iOS SDK style-layer typecheck**: PASS with `xcrun swiftc -typecheck -target arm64-apple-ios17.0-simulator -sdk <iPhoneSimulator26.5.sdk> -strict-concurrency=complete CompareTokens.swift DesignTokens.swift`, inside the shared `dev-ios-session`. This is stronger than syntax parsing but is not a whole-app build or runtime UI test.
- Independent removed-symbol reference check, generated-project plist lint and `git diff --check`: recorded in the permanent `parent-cleanup-validation.json` receipt.
- No simulator was booted. No app behavior, production call site, model/schema or localized resource was changed. No current TestFlight screenshot was inferred from code.

The initial file-deletion deferral and §5's worker-only XcodeGen restriction are superseded by this parent work. Full-app build/test, runtime UI fidelity and the actual installed-version confirmation remain pending. The cleaned source values still describe implementation; they are not substitutes for verified AS-IS evidence.

Permanent receipts: `/Users/cubxxw/.codex/visualizations/2026/10/08/01a11945-2562-7a60-b1da-5748f3dcbc43/solo-compass-core/parent-cleanup-validation.json` and `style-typecheck.json`. The source hashes in the latter match the final style files. Full-app build/test and TestFlight visual capture were not run.

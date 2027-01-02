# Roamorrow UX iteration loop — 2027-01-02

A five-round, evidence-driven UX loop run on branch `codex/ux-loop-20270102`.
Each round: an independent evaluator (Codex, `gpt-6-astra`, real simulator / web / bot
testing) scores the runnable product → the highest-leverage fixes are implemented and
verified → Grok Bots (产品品味官 / 用户体感官) and a ChatGPT strategy advisor review the
result and set the next round's scope.

Evaluation artifacts (full Codex reports, Grok Bot scores, advisor notes) live in
`docs/ux-loop/2027-01-02/`. Screenshots and raw runs stayed on the build machine.

## Score trajectory

| Round                |                    Codex real re-eval | 产品品味官 | 用户体感官 | ChatGPT advisor focus                                       |
| -------------------- | ------------------------------------: | ---------: | ---------: | ----------------------------------------------------------- |
| 1                    |                                    67 |         71 |         72 | Roadmap for rounds 2–5                                      |
| 2                    |                                    71 |         78 |         79 | Scope round 3 (continuity first, no half-translated locale) |
| 3                    |                                    76 |         82 |         83 | Round 4 boundaries; round 5 = I10 → I09; PR checklist       |
| 4                    |                                    79 |       86 * |       87 * | —                                                           |
| 5                    | 77 (regression: branch did not build) |          — |          — | —                                                           |
| 6 (fix verification) |           see `round-6/codex-eval.md` |          — |          — | —                                                           |

- The Grok Bots reviewed the merged Round 4+5 state.

Round 5's evaluator caught real regressions: `UserPreferences.seedContentVersion` had only been
added to the nested snapshot, so the iOS target did not compile, and the next-applicable window
logic could name today's already-passed window. Round 6 commit `9efa5ed5` fixed both, plus a
bot opt-out case where a failed save was reported as success on retry.

## What changed

### Round 1 — `efe8c82d` surface visit timing and label sample data honestly

- iOS place sheet shows suggested local times, typical visit length and before-you-go notes
  before the directions button.
- Evaluation fixtures are badged 示例 / Sample; invented "verified by N reporters" copy is
  replaced by a sample-data note; fixture attribution no longer leaks "curator: rubric fixture".
- Web sample mode: "sample rating, not real reports", sample confidence line, "Sample source".

### Round 2 — `644cabea` open on the exploration map and make visit timing time-aware

- The app opens on the standard exploration map; the illustrated memory atlas stays one tap away.
- Map peek card labels evaluation fixtures; the Aoyama fixture address matches its coordinates
  and walking steps.
- Visit card gains a clock-aware judgment line, simplified labels, a single footer disclaimer,
  stacked rows at accessibility sizes, and audited Chinese translations for 39 built-in cautions.
- Web sample list cards show "Sample score x/10" and "Unverified sample" instead of "may be gone".

### Round 3 — `e48dae94` keep offline results and persist sign-in recovery

- Web keeps the previous results while a new request loads/fails offline, with three honest
  offline states and refresh-failure copy that names previous results.
- iOS persists a sign-in-required notice across relaunch (only while its entry still exists)
  and shows guests a persistent composer hint ("回复需要登录；草稿会先保留在本机。").
- iOS map panel puts results before auxiliary actions at accessibility Dynamic Type sizes.

### Round 4 — `bbc1bd34`, `fe83ea7c`, `52e8c1d5`, `d1232ffe`, `13dd1fca`

- Seed content-version migration (`UserPreferences.seedContentVersion`,
  `ExperienceRepository.seedContentVersion = 2`): refreshes bundled rows in place while keeping
  completion stats/tags; the version only advances after a successful save (rollback otherwise).
- `CompanionPlacePresentation.nowJudgment`: one shared, destination-time-zone-aware judgment
  (known catalog city zones; unknown cities fall back to device time and say so) used by both
  the detail card and a new light "此刻提示" line on result rows.
- 25 built-in time-window notes get audited Chinese translations; next-window copy says
  "下个适用时段"; long timing rows stack even at default text size.
- Web retains the last successful response across a failed refresh (e.g. 503 after reconnect).

### Round 5 — `bb902e62`, `ce9ea8a2`, `eb3e1db6`, `9efa5ed5`

- Bot analytics opt-out is persisted on disk (`BOT_OPT_OUT_FILE` / `BOT_DATA_DIR`), loaded at
  start; saving failures are reported instead of claiming success; `/optin` re-enables analytics.
- Bot `Did it` / `Report` buttons say "(feedback)" and their receipts state that no visit record
  is saved and no case is opened; `/privacy` copy updated.
- New tests: opt-out store (restart persistence, corrupt file tolerance, save failure) and an
  opt-out lifecycle test that reloads the analytics module to simulate a restart.

## Verification performed

- iOS: Debug build (iPhone 17 Pro simulator, iOS 26.5); targeted XCTest suites:
  CompanionPlacePresentationTests (incl. destination-clock judgment tests), TrustBadgeMappingTests,
  CompanionHomeStoreTests, CompanionHomeFailurePresentationTests, ExperienceRepositoryExportTests — 34 tests, 0 failures.
- Web: `tsc --noEmit`, vitest 117/117.
- Bot: `tsc --noEmit`, node tests 15/15.
- Workspace: `pnpm typecheck` (9/9), `pnpm test`, `pnpm parity:check`, `pnpm localization:check`,
  `check-hardcoded-strings.sh`, `check-zh-punctuation.sh`.

## Known gaps (not claimed as done)

- `/zh → /app` locale continuity (I04) is not implemented; it needs one complete bilingual pass.
- Evaluation fixtures are still visible in the default browse stream (labelled 示例/Sample);
  isolating them behind a demo switch and removing leftover fixture-only fields is still open.
- Bot behaviour was verified by unit tests only — no live Telegram session.
- No visit-recording backend exists for a read-back check; VoiceOver was not exercised on device;
  destination time zones are mapped for the nine catalog city codes only.

## Round 5 verification and follow-up fix (`9efa5ed5`)

- Exposed `seedContentVersion` on the `UserPreferences` class (snapshot apply/construct wiring).
- `nowJudgment` searches up to 370 days ahead for the next day whose weekday/season admits a
  window; the Monday-18:00 counterexample now returns Tuesday 08:00–09:00. Result-row hints
  append the device-time suffix to the not-applicable case.
- Bot `optOut` always retries the disk save and returns the real save result.
- Re-verified: iOS build-for-testing succeeded and 31 targeted XCTests passed; bot typecheck and
  16 tests passed.

## Round 6 verification (`851c0956` / docs `59f0c413`)

Codex re-ran the fix verification on the runnable build (score 79, up from the broken round-5 build):
iOS compiled and the seeded detail card, destination clock, stacked long rows, next-applicable
window and web retained-result flows were confirmed on device/web. It also found that production
still built `ExperienceRepository()` without preferences (so the seed migration never ran), the
detail screen still showed a fixture report count, legacy 24–26 hour seed windows rendered
impossible times, and the bot opt-in failure path still gave a receipt opposite to the state.

## Independent review and follow-up fixes (`f050abbf`, `61614101`)

An independent read-only review of the full diff (77b76a1d..HEAD) raised two P1s and several P2s;
both P1s and the follow-ups were addressed:

- Explorer surfaces (card, detail, peek card, chat evidence chip, confidence badge, detail source
  rows) now show "Sample data" for evaluation fixtures instead of cross-verified / based-on-N
  claims; English sample copy no longer says "fixture"; the fixture test is locale-independent.
- Production wiring: `repo.attachPreferences(preferences)` + re-run `importSeedIfNeeded()` +
  `reload()` at app boot; refresh also runs when `seedImported` is false with existing rows;
  flags advance only after a successful save (rollback otherwise).
- Time judgment: legacy 24–26 hour seed windows normalise to 00:00–02:00; the next applicable
  slot carries a day label (明天 / weekday / N 天后); result rows and detail share one judgment.
- Bot: `track()` routes through the fail-closed `isOptedOut`; an unreadable store suppresses
  events until a save succeeds; opt-in persists before memory changes; `.bot-data/` is ignored
  and `BOT_DATA_DIR`/`BOT_OPT_OUT_FILE` + single-writer are documented; tests cover restart,
  failed-save retry, opt-in retry and fail-closed silence.
- Cautions beyond two are disclosed in both languages; untranslated time notes fall back to the
  original text instead of vanishing.

Re-verified after these fixes: iOS build-for-testing succeeded and 31 targeted XCTests passed;
bot `tsc` + 18 tests passed; `pnpm format:check`, localization and hardcoded-string checks pass.

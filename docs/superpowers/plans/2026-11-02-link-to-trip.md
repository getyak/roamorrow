# Link-to-trip eval-driven implementation plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [x]`) syntax for tracking.

**Goal:** A pasted travel link produces retained, sourced research and an editable itinerary draft, with explicit previews before changing existing plans or calendars.

**Architecture:** The foreground native ResearchCoordinator owns scoped durable research and invokes bounded domain tools. The authenticated Go travel gateway reads public sources and owns account-plan CAS and confirmed provider operations. Existing global chat receives scoped cards, never raw private account/calendar state.

**Tech Stack:** Swift/Foundation/SwiftUI/MapKit/EventKitUI, existing Go/Gin/PostgreSQL API, TypeScript core contracts, Python eval runner; existing model and provider transports.

**Spec:** [design](../specs/2026-11-02-link-to-trip-design.md), [tools](../specs/2026-11-02-link-to-trip-tools.md), [52 acceptance cases](../specs/2026-11-02-link-to-trip-acceptance.md).

## Global Constraints

- All changes stay in this isolated worktree; keep unrelated local state and services.
- Geo coordinates are `[longitude, latitude]`; timestamps are UTC with explicit IANA timezone; undated stays undated.
- Existing executor: at most 5 tools per step; task maximum 24 dispatches, 6 steps, 8 source reads, 4 web queries, 90 active seconds.
- Save materials and drafts automatically; only trusted host confirmation can apply an existing arrangement/calendar mutation.
- Unknown/blocked/partial/unavailable/uncertain remain distinct. No invented live facts, successful reads, permissions or bookings.
- Owner comes from verified authentication. Account caches and journals are scoped, encrypted and inaccessible after sign-out.
- Account formal writes use server revision CAS; local plans use local CAS. Legacy LWW cannot overwrite v2 plans.
- One-use proposal digest and versions expire after 15 minutes; unknown external writes reconcile, never blindly replay.
- No package upgrades, new accounts, silent entitlement changes, unlinked hosted PR or bypass of `.agent-pause`.
- Unit/contract evidence, native integration, real sources, real providers, CI and deployed acceptance are separate eval layers.

## Review Focus

1. A source redirects or re-resolves to local/private IPv4/IPv6: reject before connecting and do not forward credentials.
2. User changes identity/context or deletes a task during an await: no new dispatch or late content resurrection.
3. Retry follows provider success but missing receipt: preserve uncertain and reuse the stable operation identity.
4. Existing old-format plans or unknown dates encounter new drafts: preserve original owner/order and never backfill false times/ratings.
5. Calendar editor changes fields outside the app: only system-reported save, never verified binding or duplicate automatic export.

## File and interface map

- `scripts/evals/link-to-trip/`: acceptance manifest and evidence aggregator; the runner cannot turn absent results into a pass.
- `apps/api/internal/travel/`: strict wire models, safe source reader, versioned plan repository, proposal/operation execution and HTTP adapter.
- `apps/api/internal/harness/travel.go`: reuse verified auth and provider permission boundaries without adding mutation tools to the old MCP catalog.
- `apps/api/migrations/harness/0002_travel_plans.sql`: private owner-scoped plan/proposal/operation storage, CAS and receipt transactions.
- `apps/ios/SoloCompass/Models/TravelResearch.swift`: Codable shared research/context/source/draft/proposal/receipt models.
- `apps/ios/SoloCompass/Services/TravelResearch/`: pure core workspace, persistent encrypted adapter, tool dispatcher/coordinator, provider bridge and trusted confirmation.
- `apps/ios/SoloCompass/Views/CompanionHome/TravelResearch*.swift`: retained card, editable draft, map, source and exact preview surfaces.
- Existing Companion agent/store/view: link entry, response continuation, account/foreground lease and scoped-card references.
- `packages/core/src/travel-research.ts`: matching public schema shapes; TS/Swift parity coverage.

### Task 1: Executable eval registry and safe source gateway

**Files:** Create `scripts/evals/link-to-trip/{cases.json,run.py}`; `apps/api/internal/travel/{source.go,source_test.go,types.go}`; HTTP registration tests.

**Interfaces:** `SourceReader.Read(context.Context, SourceRequest) SourceResult`; result has coverage/accessStatus/blocks/parent provenance and redacted displayURL. Eval reports use `{caseId,layer,status,evidence}` with fail > unverified > pass precedence.

- [x] Write source tests for readable pages, public iframe, blocked wrapper, injection-as-data, truncation, redaction, redirect/DNS/private-address refusal.
- [x] Run `GOMAXPROCS=2 go test -p 1 ./internal/travel -run Source -count=1`; observe missing implementation failure.
- [x] Implement bounded HTTP reads using pinned public DNS, strict redirects and HTML parsing; no user cookies or mutation-capable browser.
- [x] Add eval aggregation tests proving an omitted/native/provider layer remains unverified and any failure wins.
- [x] Run affected Go/Python suites, inspect output and commit.

### Task 2: Durable plans and trusted operation authority

**Files:** `apps/api/internal/travel/{plans.go,plans_test.go,postgres.go,http.go,http_test.go,calendar.go,calendar_test.go}`; harness bridge/migration.

**Interfaces:** owner-scoped `PlanRepository`; `Preview`, `Confirm`, `GetOperation`, `Reconcile`; calendar provider interface keeps per-item receipts and stable create IDs. HTTP actor is supplied by existing AuthMiddleware, never request JSON.

- [x] Write failing tests for CAS, owner filtering, preview immutability/expiry, one-use confirmation, duplicate keys and partial/unknown provider recovery.
- [x] Implement strict request decoding, repository transactions and server-authoritative intent records; fail closed without DB/provider scope.
- [x] Add Google adapter tests at the real HTTP boundary, including ETag conflict and stable-ID readback. Keep attendees/recurrence unsupported.
- [x] Verify scoped HTTP routes reject unauthorized callers and never expose confirm through model tool routes.
- [x] Run `GOMAXPROCS=2 go test -p 1 ./...`; commit only after results are read.

### Task 3: Shared native research core and durable evals

**Files:** Swift model/core/coordinator/workspace files; `scripts/qa/travel-research-host.{swift,sh}`; TS mirror and focused tests.

**Interfaces:** `TravelResearchWorkspace` owns task/source/claim/draft/proposal snapshots; `TravelResearchCoordinator` owns `start`, `respond`, `pause`, `resume`, `cancel`, `forget`; `TravelResearchToolRouter` exports the 14-tool catalog and bounded execution. Provider functions and clock/persistence seams are injected; tests exercise production core.

- [x] Write host behavioral tests for destination priority, incomplete source evidence, draft versioning/locks, dated/undated time rules, budgets, tombstones, idempotency and scope changes.
- [x] Run the host harness and observe missing types/behavior failure.
- [x] Implement atomic scoped workspace writes and stable step/call identities, encrypted account storage, and honest partial recovery.
- [x] Implement draft-only automatic writes, exact proposal diff and trusted local/device confirmation; no model-callable confirmation.
- [x] Run host evals and TS/Swift contract parity; commit.

### Task 4: Production model/provider and chat integration

**Files:** Native research provider/gateway adapters; `CompanionHomeAgent.swift`, `CompanionHomeStore.swift`, `AgentToolPolicy.swift`; targeted XCTest.

**Interfaces:** Existing `AIService.sendAgentMessage` stays the only production model path. Chat link input creates/reuses task by persisted user-message identity. Research follow-up resumes the same task; no re-execution merely to restore cards.

- [x] Write failing integration tests for link-triggered source read, follow-up draft modification, retry reuse and unavailable-provider responses.
- [x] Wire source gateway, existing web search and read-only place/provider lookup; render confirmed provider facts separately from model interpretations.
- [x] Run foreground steps under bounded budget, existing execution journal and stable task-step identity; do not raise ordinary chat limits.
- [x] Bind account generation and scene lifecycle; pause/clear scoped references appropriately on background/sign-out/Forget Me.
- [x] Verify targeted host/XCTest behavior, localization and unchanged ordinary chat paths; commit.

### Task 5: Editable draft, map, sources and calendar preview UI

**Files:** `Views/CompanionHome/TravelResearch*.swift`; message/card integration; localized English/Chinese strings; relevant UI tests; project generation only when required.

**Interfaces:** A single draft snapshot/version drives chat card, list and MapKit pins. Host controls edit/confirm; EventKitUI returns system-reported status and never claims final fields were read back.

- [x] Write failing UI/host assertions for reachable draft edit, visible unknowns, before/after preview, reject preserving data and Apple editor cancel/save state.
- [x] Implement 44pt controls, accessible list equivalent to map, stable source links, item identity and actual retry/resume state.
- [x] Add Apple single-event editor bridge without requesting read permission; unsupported edits remain gated.
- [ ] Through `dev-ios-session`, reuse Primary iPhone build; verify narrow layout, keyboard, accessibility sizes, background/relaunch and confirmation flow. Component large-font/keyboard/relaunch/reject and Apple cancel checks passed; compact/VoiceOver/full-app acceptance remain unverified.
- [x] Run localization and relevant native gates, preserve evidence, commit.

### Task 6: End-to-end eval, independent review and delivery

**Files:** eval evidence/report and QA documentation; CI hooks for portable deterministic suites.

- [ ] Run final current-source deterministic and integration evals; output each of A01–A52 with its evidence layer and required next evidence.
- [x] Run real public-source cases, including the supplied Muse share; report blocked content honestly.
- [x] Attempt authorized real model/provider paths through existing accounts/config only. Missing consent, credentials or provider access stays unverified, never fixture-pass.
- [x] Request independent whole-branch review, fix confirmed important findings with failing regression tests, rerun affected/full applicable suites.
- [x] Retry Linear only when capability changes; create/associate issue and PR if available, otherwise preserve local commits and precise blocker. Do not fabricate a linked issue or bypass required gates.
- [ ] Record final source/CI/merge/deployment/device/provider acceptance separately. Remove only task-owned reproducible artifacts after evidence is preserved.

## Execution record

Native execution was selected to serialize machine-heavy verification. The user already authorized design and implementation by eval, so no additional plan permission checkpoint is required. Current Linear connector unavailable and disk pause are execution constraints, not permission to shrink the implemented behavior or call unverified evals complete.

Execution status: source reader, authority, native core, production bridge and UI are implemented. Migration A46/A47 and real provider/device/full-app gates remain unverified; see the implementation record. No hosted CI, merge or deployment has been claimed.

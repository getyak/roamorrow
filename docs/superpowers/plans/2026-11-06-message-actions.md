# Natural message actions implementation plan

> For agentic workers: use superpowers:subagent-driven-development; review each task and the final branch.

Goal: implement GET-415 using the approved user request and the adjacent design spec.
Architecture: persist per-part reactions/quotes in the existing store; keep presentation and cancellable on-device transcription in small views.
Tech stack: SwiftUI, UIKit context menus/gestures where needed, Speech, XCTest; iOS 17+.
Spec: ../specs/2026-11-06-message-actions-design.md

Global constraints: preserve audio/data, current user authorization, local-only transcription, English/Chinese, Dynamic Type, 44pt actions, Reduce Motion.
Review focus: stale recognition after navigation/clear; disk failure rollback; paragraph isolation; vertical scroll arbitration; legacy snapshot/heart compatibility.

1. [x] Persistence: add failing host/XCTest coverage for per-part reactions, exact quotes and sent-audio transcript preservation; implement optional Codable fields and store mutations; verify rollback and round-trip.
2. [x] Bubble UI: one menu/preview per displayed bubble; inline quick reactions plus more picker; per-part copy/quote; left swipe reveals quote action and accessibility fallback. Native UI tests exercise selection isolation, reactions and quote cancellation.
3. [x] Voice UI: automatically transcribe visible sent audio, show inline text/loading/retry, cancel when inactive/backgrounded; preserve original bytes, prevent duplicate transcript display. Build/typecheck and test real production view/store with isolated fixtures.
4. [ ] Delivery: independent review, affected tests/localization, primary simulator UI and screenshots; publish linked PR, read CI and merge only after required gates pass; preserve blocker in Linear.

Local verification complete: full app test build, UI16/16, host175, audio25. Delivery task remains open solely for hosted CI/merge; account Actions budget blocks jobs. Formal evidence and screenshots are in docs/qa/message-actions-20261106/.

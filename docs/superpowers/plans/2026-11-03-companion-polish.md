# Companion Polish Implementation Plan

**Goal:** Implement GET-373's compact identity, quiet map, and recent-photo attachments.
**Architecture:** Existing mounted SwiftUI surfaces retain their state. A bounded PhotoKit adapter owns cancellable media requests; existing media staging owns drafts.
**Tech Stack:** iOS 17+, SwiftUI, MapKit, Photos; complete concurrency checking.
**Spec:** docs/superpowers/specs/2026-11-03-companion-polish-design.md

## Constraints and review focus

Preserve user identity/draft/location ownership; 44pt actions; both localizations; no simulator state erasure. Check cancel-before-request-ID, duplicate callbacks, permission revocation, delayed camera callbacks while inactive, and large text overflow.

## Tasks

- [x] Header: update CompanionHomeView, identity fallback/resources and identity tests; adapt identity UI assertions to the combined button. Run focused identity tests.
- [x] Map: update CompanionNearbyView and MapWorkspaceControls to remove manual refresh/duplicate controls; hide full secondary chrome during user camera motion and restore safely. Verify actual map gestures and nearby/saved/search behavior.
- [x] Photos: add a PhotoKit adapter/recent-photo view; integrate above a compact action grid in CompanionAttachmentPicker; keep system picker and error/cancel/draft behavior. Update permission copy/config and focused cancellation/authorization tests.
- [ ] Verify: regenerate Xcode project, build once under dev-ios-session with registered artifacts, run affected XCTest/native UI checks; inspect captured screenshots; run localization/style checks. Independent review, fix confirmed issues, create linked PR, pass latest-head CI and merge without bypasses.

Local implementation, review and acceptance are complete: 58 unit and six product UI cases passed. Remote CI could not start because of the GitHub account billing/spending gate; Vercel separately reports private-org plan eligibility. PR #701 and GET-373 remain open; no merge or release was performed.

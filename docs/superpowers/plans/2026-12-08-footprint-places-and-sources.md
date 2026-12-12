# Footprint Places and Sources Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Group repeated stops on the footprint map, make their records actionable, and let users choose an automatic photo source and remove individual records.

**Architecture:** Reuse visit grouping and duration accounting for a map projection derived from the filtered journal. Route edits through the account-scoped recorder and its sync outbox. Keep the selected Photos album in the existing per-journal preferences.

**Tech Stack:** SwiftUI, MapKit, PhotoKit, SQLite, Go and PostgreSQL.

**Spec:** The approved place-card direction in this chat and the follow-up request for configurable automatic photo import and granular deletion.

## Global Constraints

- Keep the iOS 17 minimum and use the current Apple Photos permission flow.
- Preserve individual visits in the place history and count overlapping dwell intervals once.
- Preserve existing imports when changing the selected album. Incomplete Photos access cannot justify removing a missing import.
- Require confirmation for deleting recorded items. Delete only the visit, imported photo or selected section shown.

## Review Focus

- A new visit and a zoom change must keep the selected place understandable.
- Nearby records with different confirmed names must remain distinguishable by place.
- Album changes, limited access, and account switches must not infer deletions from missing photos.
- Route deletion must leave adjacent visits, photos and independent routes intact.
- Deleted records must not reappear when a source rescans or a device uploads older data.

### Task 1 — Place pins and details

- [x] Extract the shared grouping from `FootprintReview` and keep a background-computed place projection in the companion map state.
- [x] Add a compact place summary and a detail sheet with visit rows, related photos and the existing journal and naming editors.
- [x] Exercise grouping and overlap accounting with synthetic visits, including adjacent differently named places.

### Task 2 — Photo import source

- [x] Keep Favorites as the default and add a chooser for visible Apple Photos albums in Footprint Settings.
- [x] Scope automatic removal to photos imported by the currently scanned source, with the existing full-access restriction.
- [x] Verify imported photos from Favorites and another source remain separate in the journal. The thumbnail payload is the existing sync format.

### Task 3 — Granular deletion

- [x] Add a transactional removal by exact IDs in the recorder, checked against the current journal.
- [x] Add confirmation affordances to place or journal rows and to the recorded route section list.
- [x] Support movement tombstones in the Go sync path and verify validation and stale uploads in an isolated PostgreSQL test database.

### Task 4 — Verification

- [x] Run the native SQLite and grouping checks, Go footprint tests against isolated PostgreSQL, and a signed Release build.
- [x] Exercise the 14-visit place card, detail navigation, deletion confirmation and temporary album selection on the iPhone 15. Restore Favorites and remove the empty test album.

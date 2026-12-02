# Roamorrow Agent Daily Brief Implementation Plan

**Goal.** Let a traveler ask about nearby food and create a daily, time-zone-aware travel brief from Companion chat.

**Architecture.** Swift owns permitted foreground location, MapKit and device cards. The existing Go API owns authenticated schedules, PostgreSQL execution, account-scoped reports and delivery. An optional private worker composes a short brief with DeepSeek over approved evidence. No scheduled run depends on a foreground device.

**Tech stack.** SwiftUI, MapKit, Go, private PostgreSQL, APNs, DeepSeek Harness SDK.

## Sequence

1. Start with N01–N07 and a failing host or XCTest. Admit an explicitly requested, fresh authorized location for nearby chat, retain the frozen search origin through retries, and keep a usable response when the location is unavailable. Keep map-area requests independent. Test before fitting into the shared iOS build.
2. Implement B01–B05 in the Go report composer. Read only account-authorized synced footprint summaries and use the explicitly selected destination. Keep provider failure, partial coverage and missing sources visible. DSH receives only projected evidence. Test structured reports and same-account readback.
3. Implement S01–S05 in a PostgreSQL store and authenticated Go API. Make create/update replay-safe, compute the next occurrence in the schedule timezone, claim atomically, keep report and notification outbox in the same transaction, and reject stale schedule revisions. Add Companion schedule preview, confirmation, edit, pause and report history.
4. Implement P01–P04 behind opt-in delivery. Reuse APNs registration, enforce device ownership, send a generic alert only after a readable report, and route taps to the same report. Test APNs adapter failure and receipt states before claiming native presentation.
5. Import the 24-case evidence catalog and run targeted regressions, isolated PostgreSQL, the applicable iOS build and acceptance. Report real-model, provider and installed-device evidence independently.

## Review focus

- Same owner plus schedule id and revision on every mutation and result.
- Old workers cannot commit after pause, edit, deletion or authorization change.
- Midnight, DST and short server outage preserve the user's local calendar.
- Notifications carry a generic title and an independently authorized report identifier.
- Nearby search uses a bounded, authorized current fix for explicit proximity requests. Map selection does not describe physical location.
- A failed provider or a fixture-only run does not establish a live recommendation or successful notification.

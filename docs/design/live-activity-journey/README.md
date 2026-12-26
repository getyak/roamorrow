# Journey Live Activity — device walkthrough

Captured on iPhone 15 (iOS 27.2) from a Debug build of `com.solocompass.app`, using the
DEBUG-only **Dynamic Island demo** in Footprints → Recording settings
(`IslandDemoDriver`). The demo feeds the same `LiveActivityService` the recorder uses, so
the widget renders exactly what a journey produces without waiting for GPS, motion and
altitude to cooperate. It never writes to the footprint log.

## What the island shows now

- **Stage medallion** — every footprint stage has its own ringed glyph and accent colour:
  walking keeps the paper-cut traveller in ochre; park and hiking share moss, running uses
  ember, cycling and transit use sky, café uses latte, stop uses mist. The keyline tint,
  medallion, distance figure, trail motif and whisper dash all follow the same accent.
- **Expanded island** — medallion + title/neighbourhood + stage whisper + timer, stage
  label and distance in the trailing column.
- **Lock screen** — same medallion, title and whisper beside the metrics, with a tinted
  trail motif underneath.
- **Route activities** — the non-companion route glyph is now a curved path
  (`point.topleft.down.to.point.bottomright.curvepath`) instead of the north arrow.
- **Whispers** — 12 stages plus the stale state have one quiet line each, in English and
  Simplified Chinese (`walk.whisper.*` in the widget string tables).

## Evidence

- `compact-states.jpg` — compact island for walking, park stroll, café stop, running,
  hiking and cycling.
- `expanded-states.jpg` — the same six stages long-pressed open on the Home Screen.
- `expanded-walking-full.jpg`, `expanded-cafe-full.jpg`, `expanded-cycling-full.jpg` —
  full-frame context shots.

Created with the DEBUG driver: **Footprints → (record settings) → Dynamic Island demo →
Start island demo**, then press Home. Six stages × 4.5 s.

## Verified on this device

- Device build with Xcode 27.2 (`build-for-testing`, Debug, iPhone 15) succeeded.
- `FootprintJourneyClassifierTests` (19) and `LiveActivityServiceTests` (11) ran on the
  iPhone: 30 tests, 0 failures.
- All six stages were captured compact and expanded on the real Home Screen.

## Not verified

- **Lock screen capture** — the device is passcode-protected, so locking it would need a
  manual unlock. The lock screen uses the same components as the expanded island
  (`WalkIslandMark`, `WalkActivityTitle`, `WalkActivityWhisper`, `WalkTrailMotif`), but no
  lock screen screenshot is included.
- **Outdoor stage transitions** — the walkthrough drives the stages directly; real
  GPS/motion/altitude transitions are covered by the classifier unit tests, not by an
  outdoor walk.
- **Chinese rendering on device** — the device language is English; the zh-Hans whisper
  strings were added and linted but not screenshotted.

## The blue arrow is iOS, not Roamorrow

When no Live Activity is active but background location is on, iOS shows its
`SBSystemApertureStatusBarPillElement - BackgroundLocation` pill in the Dynamic Island —
the stiff blue arrow is the system's background-location indicator, not our widget. While a
journey Live Activity is running, the stage medallion replaces it (see the screenshots);
once the activity ends, the system pill returns.

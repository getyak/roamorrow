# Companion header, map, and photos (GET-373)

The user requested a quieter iOS conversation/map and a recent-photo row in the attachment menu. Proceed autonomously under the supplied project instructions.

- Combine the bundled transparent portrait and editable name in one glass capsule, with a circular portrait surface. Default empty names to RAM, preserve saved identities. Keep the menu on the left, remove the city on the right, and retain an explicit keyboard-dismiss control while editing.
- Keep city/location ownership on the map. Use one nearby/saved switch, one category entry, and a locate control; remove the manual area-refresh button and duplicate city/favorite controls. Search and selected-message return remain reachable. During user camera motion hide secondary header/controls/panel, then restore after a short idle interval. Programmatic camera changes do not hide chrome. VoiceOver/large text keep stable controls. Keep navigation/itinerary available.
- Show up to 12 recent authorized images horizontally above compact attachment actions. Request PhotoKit access only after an explicit action; limited access shows only allowed images. System PhotosPicker remains available without library access. Selecting one photo stages its original using the existing preparation/size limit and never sends. Cancel/disappear cancels loading; empty/denied/restricted states remain usable. Refresh on foreground to reflect changed permissions.

Approach: refine existing SwiftUI components and native PhotoKit. A Live Activity is inappropriate for an in-app header; replacing the native picker would add unnecessary complexity. Reuse existing identity persistence, original-media staging, map provenance, and accessibility glass fallback. No new dependencies, synthetic user content, or provider requests.

Verify identity fallback/persistence, request cancellation races, relevant media/map tests, native header editing/restart, map panning/restoration/search/saved, denied/limited/empty photo states, actual photo staging, draft continuity, Chinese/English and accessibility. Preserve evidence, request independent review for photo access/cancellation, then normal PR/CI/merge gates.

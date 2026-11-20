# Natural message actions — GET-415

User-authorized scope: automatically transcribe sent voice messages inline; focus only one visible bubble on long press; per-bubble emoji reactions; right-to-left swipe to quote.

Use the existing SwiftUI companion chat, local atomic snapshots and Apple on-device Speech. Keep audio bytes and drafts on cancellation/failure. Speech success is not proven by Simulator UI tests. No remote ASR provider or fabricated assistant reactions.

Each visible paragraph bubble owns its menu, copy text, quotation and reactions. Identity is parent UUID plus zero-based displayed-part index. Quotation stores only selected text (600 characters maximum) and optional part index; original parent text and source metadata stay intact. Old snapshots decode with optional new fields; legacy hearts remain visible. Reactions toggle, persist and roll back on write failure.

Leftward horizontal drag reveals a 44pt quote action; vertical scrolling and child controls retain priority. Reduce Motion removes spring movement; VoiceOver exposes the same actions. Use existing warm colors, system typography and Dynamic Type. Native context menus preview one bubble; a small emoji selection sheet supplies additional emoji.

Sent audio displays a compact playback row and visible transcript. Missing transcripts start once while the conversation is active; failed attempts are retained and offer retry. Leaving the feature/backgrounding cancels recognition; temporary inactivity during the system Speech consent alert does not revoke authorization. Successful transcript writes target entry/attachment IDs, never composer text or unrelated messages. If recognition finishes after clear/removal, reject it. New voice turns abort the model response when recognition fails, so unreadable audio is never treated as model input. Do not trigger new model responses by transcribing historical audio.

Alternatives considered: whole-response context menu (causes current grouping bug); splitting persisted AI history (changes runtime identity); presentation-only part identity (chosen, preserves runtime contracts). Exact colors and gesture implementation use current platform primitives.

Hosted CI currently cannot start because of Actions budget. Local/native evidence and blocked hosted gates must be reported separately; no merge or issue completion before the required gates pass.

References: [Slack reactions](https://slack.com/help/articles/202931348-Use-emoji-and-reactions), [Apple context-menu previews](<https://developer.apple.com/documentation/swiftui/view/contextmenu(menuitems:preview:)>). Product behavior follows the current user request; the references inform native interaction details.

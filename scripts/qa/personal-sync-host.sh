#!/bin/bash
# Exercise the production merge and wire representations on macOS without a simulator.
set -euo pipefail
root="$(cd "$(dirname "$0")/../.." && pwd)"
source="$root/apps/ios/SoloCompass/Services/PersonalSync.swift"
work="$(mktemp -d)"
trap 'rm "$work/main.swift"; rmdir "$work"' EXIT
sed '/^@MainActor @Observable/,$d' "$source" > "$work/main.swift"
cat >> "$work/main.swift" <<'SWIFT'
let home = Data("\"synthetic-private\"".utf8)
let newer = Data("\"updated\"".utf8)
let initial = PersonalBaseline()
let record = ["private.home": home]
let removed = ["private.home": Data()]
let base = PersonalBaseline(revision: 1, hashes: record.mapValues(PersonalBaseline.digest))
precondition(initial.merge(local: [:], remote: record) == record)
precondition(initial.merge(local: record, remote: removed).isEmpty)
precondition(base.changes(in: [:]) == removed)
precondition(base.merge(local: [:], remote: record).isEmpty)
precondition(base.merge(local: ["private.home": newer], remote: removed).isEmpty)
precondition(base.merge(local: ["private.home": newer], remote: record)["private.home"] == newer)
precondition(base.merge(local: ["private.home": home, "other": home], remote: ["private.home": newer])
             == ["private.home": newer, "other": home])
precondition(base.merge(local: record, remote: [:]).isEmpty)
precondition(base.changes(in: record).isEmpty)
let wire = try JSONEncoder().encode(PersonalSyncRequest(domain: "places", revision: 1, changes: base.changes(in: [:])))
let dict = try JSONSerialization.jsonObject(with: wire) as! [String: Any]
precondition(dict["changes"] as? [String: String] == ["private.home": ""])
let response = try JSONDecoder().decode(PersonalSyncReply.self,
    from: Data(#"{"applied":false,"revision":2,"records":{"private.home":""}}"#.utf8))
precondition(response.records == removed)
var prefs = PersonalRecords()
try prefs.put("favoritedExperiences.place", true)
try prefs.put("favoritedRouteIds.route", true)
let favorites = try prefs.group("favoritedExperiences.", as: Bool.self)
precondition(favorites == ["place": true])
print("Personal sync merge and wire checks passed")
SWIFT
xcrun swift "$work/main.swift"

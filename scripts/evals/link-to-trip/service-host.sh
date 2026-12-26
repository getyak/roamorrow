#!/usr/bin/env bash
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/../../.." && pwd)"
OUT="${TRAVEL_EVAL_ARTIFACT_DIR:?set a task-owned artifact directory}"
mkdir -p "$OUT"
CORE="$ROOT/apps/ios/SoloCompass/Services/AgentRuntime"
swiftc -target "$(uname -m)-apple-macosx14.0" -swift-version 5 -strict-concurrency=complete -warnings-as-errors -parse-as-library \
 "$CORE/AgentRuntimeModels.swift" "$CORE/AgentToolPolicy.swift" "$CORE/AgentToolExecutor.swift" "$CORE/FileAgentExecutionJournal.swift" \
 "$ROOT/apps/ios/SoloCompass/Models/TravelResearch.swift" "$ROOT/apps/ios/SoloCompass/Models/TripImportMarkdown.swift" \
 "$ROOT/apps/ios/SoloCompass/Models/CalendarCoordination.swift" \
 "$ROOT/apps/ios/SoloCompass/Services/KeychainStore.swift" \
 "$ROOT/apps/ios/SoloCompass/Services/PrivateConnection.swift" \
 "$ROOT/apps/ios/SoloCompass/Services/TravelResearch/"*.swift \
 "$ROOT/scripts/evals/link-to-trip/native/Boundaries.swift" \
 "$ROOT/scripts/evals/link-to-trip/service-host.swift" -o "$OUT/service-host"
"$OUT/service-host" "$OUT"

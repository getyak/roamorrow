#!/usr/bin/env bash
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/../../.." && pwd)"
OUT="${TRAVEL_EVAL_ARTIFACT_DIR:?set a private task-owned artifact directory}"
mkdir -p "$OUT"
chmod 700 "$OUT"
CORE="$ROOT/apps/ios/SoloCompass/Services/AgentRuntime"
swiftc -swift-version 5 -strict-concurrency=complete -warnings-as-errors -parse-as-library \
 "$CORE/AgentRuntimeModels.swift" "$CORE/AgentToolPolicy.swift" "$CORE/AgentToolExecutor.swift" "$CORE/FileAgentExecutionJournal.swift" \
 "$ROOT/apps/ios/SoloCompass/Models/TravelResearch.swift" \
 "$ROOT/apps/ios/SoloCompass/Services/TravelResearch/TravelResearchWorkspace.swift" \
 "$ROOT/apps/ios/SoloCompass/Services/TravelResearch/TravelResearchCoordinator.swift" \
 "$ROOT/apps/ios/SoloCompass/Services/TravelResearch/TravelResearchTools.swift" \
 "$ROOT/scripts/evals/link-to-trip/live-model.swift" -o "$OUT/live-model"
"$OUT/live-model" "$OUT"
python3 "$ROOT/scripts/evals/link-to-trip/availability.py" "$OUT"

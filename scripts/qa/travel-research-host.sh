#!/usr/bin/env bash
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
OUT="${TRAVEL_EVAL_ARTIFACT_DIR:-$(mktemp -d "${TMPDIR:-/tmp}/travel-research-host.XXXXXX")}"
mkdir -p "$OUT"
CORE="$ROOT/apps/ios/SoloCompass/Services/AgentRuntime"
swiftc -swift-version 5 -strict-concurrency=complete -warnings-as-errors -parse-as-library \
  "$CORE/AgentRuntimeModels.swift" "$CORE/AgentToolPolicy.swift" \
  "$CORE/AgentToolExecutor.swift" "$CORE/FileAgentExecutionJournal.swift" \
  "$ROOT/apps/ios/SoloCompass/Models/TravelResearch.swift" \
  "$ROOT/apps/ios/SoloCompass/Services/TravelResearch/TravelResearchWorkspace.swift" \
  "$ROOT/apps/ios/SoloCompass/Services/TravelResearch/TravelResearchCoordinator.swift" \
  "$ROOT/scripts/qa/travel-research-host.swift" -o "$OUT/travel-research-host"
"$OUT/travel-research-host" "$OUT"

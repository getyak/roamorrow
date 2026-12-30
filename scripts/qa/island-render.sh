#!/usr/bin/env bash
# Run on the QA Mac. Renders the widget views with synthetic data, never a real activity.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
OUT="${ISLAND_ARTIFACT_DIR:-$(dev-storage-guard new-artifact roamorrow-island)}"
mkdir -p "$OUT"
OUT="$(cd "$OUT" && pwd)"
echo "Island render evidence: $OUT"
cd "$ROOT/apps/ios"
APP="$OUT/Probe.app"
mkdir -p "$APP"
cp -R SoloCompassWidgets/*.lproj "$APP/"
cat > "$APP/Info.plist" <<'XML'
<?xml version="1.0" encoding="UTF-8"?><plist version="1.0"><dict>
<key>CFBundleIdentifier</key><string>com.solocompass.localrender</string>
<key>CFBundleExecutable</key><string>Probe</string><key>CFBundleDevelopmentRegion</key><string>en</string>
<key>CFBundlePackageType</key><string>APPL</string><key>CFBundleVersion</key><string>1</string>
<key>CFBundleShortVersionString</key><string>1.0</string></dict></plist>
XML
xcrun actool SoloCompassWidgets/Assets.xcassets --compile "$APP" --platform iphonesimulator \
  --minimum-deployment-target 17.0 --target-device iphone
# Compile in the same file as the private ActivityKit region views, without
# increasing their visibility in the shipped extension.
cat SoloCompassWidgets/SoloCompassLiveActivity.swift "$ROOT/scripts/qa/island-render.swift" > "$OUT/Renderer.swift"
xcrun --sdk iphonesimulator swiftc -target "$(uname -m)-apple-ios17.0-simulator" \
  -sdk "$(xcrun --sdk iphonesimulator --show-sdk-path)" -parse-as-library -D COMPANION_WIDGET_EXTENSION \
  SoloCompass/Shared/{SoloCompassActivityAttributes,CompanionRouteArrivalIntent,WalkCompanionMark}.swift \
  SoloCompassWidgets/{IslandComponents,IslandPalette,LockScreenLiveActivityView,RouteWalkingMascot}.swift \
  "$OUT/Renderer.swift" -o "$APP/Probe"
codesign -fs - "$APP"
export OUT
dev-ios-session run -- bash -eu -c '
  for lang in zh-Hans en; do
    for phase in day night; do
      export SIMCTL_CHILD_QA_PATH="$OUT/$lang-$phase"
      mkdir -p "$SIMCTL_CHILD_QA_PATH"
      xcrun simctl spawn "$IOS_SIMULATOR_ID" "$OUT/Probe.app/Probe" \
        -AppleLanguages "($lang)" -ExpectedLanguage "$lang" -Phase "$phase"
    done
  done
'

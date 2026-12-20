#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"
out="${1:?Provide an absolute destination directory}"
[[ "$out" = /* && "$(uname -m)" = arm64 ]] || exit 2
mkdir -p "$out"
app="$out/Roamorrow Host.app"
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources"
if [[ "${2:-}" != --prebuilt ]]; then
  docker build -t roamorrow-unified-api:2135 --build-arg SOURCE_REVISION="$(git rev-parse HEAD)" ../api
  docker build -t roamorrow-unified-worker:2135 --target openai ../agent-worker
  docker pull postgres:18-alpine
fi
docker tag postgres:18-alpine roamorrow-unified-postgres:2121
docker image inspect --format '{{.Id}}' roamorrow-unified-api:2135 roamorrow-unified-worker:2135 roamorrow-unified-postgres:2121 > "$app/Contents/Resources/images.txt"
docker save roamorrow-unified-api:2135 roamorrow-unified-worker:2135 roamorrow-unified-postgres:2121 | gzip -1 > "$app/Contents/Resources/server.tar.gz"
cp compose.yaml "$app/Contents/Resources/"
if [[ -f "${HOST_ICON:-}" ]]; then cp "$HOST_ICON" "$app/Contents/Resources/AppIcon.icns"; fi
cp Info.plist "$app/Contents/"
xcrun swiftc -O -parse-as-library -target arm64-apple-macos14 Host.swift LocalBridge.swift ModelCatalog.swift ToolSettings.swift -o "$app/Contents/MacOS/RoamorrowHost"
codesign --force --sign "${HOST_SIGN_IDENTITY:?Set a signing identity}" --timestamp=none --options runtime "$app"
codesign --verify --strict --deep "$app"

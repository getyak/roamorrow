#!/bin/bash
set -eu
cd "$(dirname "$0")/.."
root=$(mktemp -d)
trap 'rm -rf "$root"' EXIT
sed '/^@main/,$d' Host.swift > "$root/Deployment.swift"
xcrun swiftc -target arm64-apple-macos14 -parse-as-library "$root/Deployment.swift" ModelCatalog.swift ToolSettings.swift LocalBridge.swift ../ios/SoloCompass/Services/PrivateConnection.swift tests/Protocol.swift -o "$root/test"
"$root/test"

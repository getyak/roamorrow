#!/usr/bin/env bash
set -euo pipefail
SOURCE_ROOT="$1"
ARTIFACT_ROOT="$2"
RELEASE_VERSION="$3"
RELEASE_BUILD="$4"
APPLE_KEY_PATH="$5"
APPLE_KEY_ID="$6"
APPLE_ISSUER="$7"
APPLE_TEAM="$8"
SOURCE_REVISION="$(git -C "$SOURCE_ROOT" rev-parse HEAD)"
FIRST_PARTY_AUTH=false
if [[ -f "$SOURCE_ROOT/.env" ]]; then
  configured_auth=$(awk -F= '$1=="SOLO_FIRST_PARTY_AUTH" {print $2; exit}' "$SOURCE_ROOT/.env")
  FIRST_PARTY_AUTH="${configured_auth:-false}"
fi
bash "$SOURCE_ROOT/scripts/generate_secrets.sh"
cd "$SOURCE_ROOT/apps/ios"
xcodegen generate --spec project.yml
PIN_DESTINATION="$SOURCE_ROOT/apps/ios/SoloCompass.xcodeproj/project.xcworkspace/xcshareddata/swiftpm"
mkdir -p "$PIN_DESTINATION"
cp "$SOURCE_ROOT/apps/ios/Package.resolved" "$PIN_DESTINATION/Package.resolved"
SDK_ARGS=(-scmProvider system -onlyUsePackageVersionsFromResolvedFile -disableAutomaticPackageResolution -skipPackageUpdates)
if [[ -n "${ROAMORROW_SWIFT_PACKAGE_CACHE:-}" ]]; then
  SDK_ARGS+=(-packageCachePath "$ROAMORROW_SWIFT_PACKAGE_CACHE")
fi
xcodebuild archive \
  -jobs 2 \
  "${SDK_ARGS[@]}" \
  -project SoloCompass.xcodeproj -scheme SoloCompass -configuration Release \
  -destination 'generic/platform=iOS' \
  -derivedDataPath "$ARTIFACT_ROOT/DerivedData" \
  -archivePath "$ARTIFACT_ROOT/SoloCompass.xcarchive" \
  -allowProvisioningUpdates -authenticationKeyPath "$APPLE_KEY_PATH" \
  -authenticationKeyID "$APPLE_KEY_ID" -authenticationKeyIssuerID "$APPLE_ISSUER" \
  CODE_SIGN_STYLE=Automatic "DEVELOPMENT_TEAM=$APPLE_TEAM" \
  CODE_SIGN_IDENTITY="Apple Development" \
  "MARKETING_VERSION=$RELEASE_VERSION" "CURRENT_PROJECT_VERSION=$RELEASE_BUILD" \
  "ROAMORROW_FIRST_PARTY_AUTH=$FIRST_PARTY_AUTH" \
  "ROAMORROW_SOURCE_REVISION=$SOURCE_REVISION"
xcodebuild -exportArchive -archivePath "$ARTIFACT_ROOT/SoloCompass.xcarchive" \
  -exportPath "$ARTIFACT_ROOT/Export" -exportOptionsPlist "$ARTIFACT_ROOT/ExportOptions.plist" \
  -allowProvisioningUpdates -authenticationKeyPath "$APPLE_KEY_PATH" \
  -authenticationKeyID "$APPLE_KEY_ID" -authenticationKeyIssuerID "$APPLE_ISSUER"

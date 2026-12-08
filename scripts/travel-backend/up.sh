#!/usr/bin/env bash
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
export TRAVEL_RUNTIME_ENV="${TRAVEL_RUNTIME_ENV:?Set the absolute private travel runtime env path}"
export SOURCE_REVISION="${SOURCE_REVISION:-$(git -C "$ROOT" rev-parse HEAD)}"
[[ "$SOURCE_REVISION" =~ ^[0-9a-f]{40}$ ]] || { echo 'A full reviewed source revision is required' >&2; exit 64; }
CURRENT_REVISION="$(git -C "$ROOT" rev-parse HEAD)"
[[ "$SOURCE_REVISION" == "$CURRENT_REVISION" ]] || { echo 'Revision differs from this checkout' >&2; exit 65; }
[[ -z "$(git -C "$ROOT" status --porcelain)" ]] || { echo 'Use a clean reviewed checkout' >&2; exit 65; }
python3 "$ROOT/scripts/travel-backend/config.py" "$TRAVEL_RUNTIME_ENV"
export TRAVEL_TESTFLIGHT_FEED_DIR="${TRAVEL_TESTFLIGHT_FEED_DIR:-$HOME/.local/share/roamorrow/testflight-feed}"
[[ "$TRAVEL_TESTFLIGHT_FEED_DIR" == /* ]] || { echo 'TestFlight feed directory must be absolute' >&2; exit 64; }
mkdir -p -m 0755 "$TRAVEL_TESTFLIGHT_FEED_DIR"
DC=(docker compose --env-file "$TRAVEL_RUNTIME_ENV" -f "$ROOT/deploy/compose.travel.yml")
"${DC[@]}" config --quiet
BUILD_ROOT="$(dev-storage-guard new-artifact travel-backend-build)"
cleanup_build() { dev-storage-guard remove-artifact "$BUILD_ROOT"; }
trap cleanup_build EXIT
# BSD tar can stop reading at the archive terminator before Git finishes writing.
SOURCE_ARCHIVE="$BUILD_ROOT/source.tar"
git -C "$ROOT" archive --format=tar --output="$SOURCE_ARCHIVE" "$SOURCE_REVISION" apps/api
tar -xf "$SOURCE_ARCHIVE" -C "$BUILD_ROOT"
rm "$SOURCE_ARCHIVE"
if [[ -n "${TRAVEL_GO_BIN:-}" ]]; then
  # Reuse the verified host toolchain and cached pinned runtime image without
  # changing dependencies or the shared Docker daemon's network settings.
  [[ "$TRAVEL_GO_BIN" == /* && -x "$TRAVEL_GO_BIN" ]] || { echo 'An absolute Go executable is required' >&2; exit 64; }
  REQUIRED_GO="$(awk '$1 == "go" {print $2}' "$BUILD_ROOT/apps/api/go.mod")"
  [[ "$(GOTOOLCHAIN=local "$TRAVEL_GO_BIN" env GOVERSION)" == "go$REQUIRED_GO" ]] || { echo 'Host Go version differs from go.mod' >&2; exit 65; }
  PREBUILT_DOCKERFILE="$BUILD_ROOT/apps/api/Dockerfile.prebuilt"
  git -C "$ROOT" show "$SOURCE_REVISION:deploy/Dockerfile.travel-prebuilt" > "$PREBUILT_DOCKERFILE"
  RUNTIME_BASE="$(awk 'toupper($1) == "FROM" { print (NF == 2 ? $2 : $0) }' "$PREBUILT_DOCKERFILE")"
  [[ "$RUNTIME_BASE" =~ ^alpine@sha256:[0-9a-f]{64}$ ]] || { echo 'Prebuilt Dockerfile must name one digest-pinned Alpine base' >&2; exit 65; }
  docker image inspect "$RUNTIME_BASE" >/dev/null
  docker run --rm --network none "$RUNTIME_BASE" test -s /etc/ssl/cert.pem
  TARGET_ARCH="$(docker info --format '{{.Architecture}}')"
  case "$TARGET_ARCH" in aarch64|arm64) TARGET_ARCH=arm64 ;; x86_64|amd64) TARGET_ARCH=amd64 ;; *) echo 'Unsupported Docker architecture' >&2; exit 65 ;; esac
  (cd "$BUILD_ROOT/apps/api" && GOWORK=off GOENV=off GOFLAGS= GOTOOLCHAIN=local "$TRAVEL_GO_BIN" mod verify)
  (cd "$BUILD_ROOT/apps/api" && GOWORK=off GOENV=off GOFLAGS= GOTOOLCHAIN=local GOMAXPROCS=2 CGO_ENABLED=0 GOOS=linux GOARCH="$TARGET_ARCH" \
    "$TRAVEL_GO_BIN" build -mod=readonly -p 2 -trimpath -ldflags "-X main.buildRevision=$SOURCE_REVISION" -o api-server .)
  docker build --pull=false --network=none -f "$PREBUILT_DOCKERFILE" \
    -t "roamorrow-travel-api:$SOURCE_REVISION" "$BUILD_ROOT/apps/api"
else
  docker build --build-arg "SOURCE_REVISION=$SOURCE_REVISION" -t "roamorrow-travel-api:$SOURCE_REVISION" "$BUILD_ROOT/apps/api"
fi
IMAGE_ID="$(docker image inspect "roamorrow-travel-api:$SOURCE_REVISION" --format '{{.Id}}')"
printf 'Built immutable source %s as image %s\n' "$SOURCE_REVISION" "$IMAGE_ID"
"${DC[@]}" up -d --wait db
BACKUP_DIR="${TRAVEL_BACKUP_DIR:-$HOME/.local/share/roamorrow/travel-backend/backups}"
umask 077
mkdir -p "$BACKUP_DIR"
BACKUP_FILE="$BACKUP_DIR/pre-${SOURCE_REVISION}-$(date -u +%Y%m%dT%H%M%SZ).dump"
"${DC[@]}" exec -T db sh -c 'pg_dump -Fc -U "$POSTGRES_USER" -d "$POSTGRES_DB"' > "$BACKUP_FILE"
"${DC[@]}" run --rm migrate
"${DC[@]}" up -d --wait api
python3 "$ROOT/scripts/travel-backend/probe.py" --origin http://127.0.0.1:4437 --revision "$SOURCE_REVISION" --loopback
printf 'Backend ready; source=%s; pre-migration backup retained privately.\n' "$SOURCE_REVISION"

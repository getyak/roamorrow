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
DC=(docker compose --env-file "$TRAVEL_RUNTIME_ENV" -f "$ROOT/deploy/compose.travel.yml")
"${DC[@]}" config --quiet
BUILD_ROOT="$(dev-storage-guard new-artifact travel-backend-build)"
cleanup_build() { dev-storage-guard remove-artifact "$BUILD_ROOT"; }
trap cleanup_build EXIT
git -C "$ROOT" archive "$SOURCE_REVISION" apps/api | tar -xf - -C "$BUILD_ROOT"
docker build --build-arg "SOURCE_REVISION=$SOURCE_REVISION" -t "roamorrow-travel-api:$SOURCE_REVISION" "$BUILD_ROOT/apps/api"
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

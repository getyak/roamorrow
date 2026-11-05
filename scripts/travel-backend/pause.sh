#!/usr/bin/env bash
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
export TRAVEL_RUNTIME_ENV="${TRAVEL_RUNTIME_ENV:?Set the private travel runtime env path}"
export SOURCE_REVISION="${SOURCE_REVISION:?Set the deployed source revision}"
docker compose --env-file "$TRAVEL_RUNTIME_ENV" -f "$ROOT/deploy/compose.travel.yml" stop api db
printf 'Travel beta paused. Persistent database and backups retained.\n'

#!/usr/bin/env bash
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
# Intentionally no shared image prune, broad --remove-orphans or cloud upload.
exec python3 "$ROOT/scripts/web/deploy.py" "$@"

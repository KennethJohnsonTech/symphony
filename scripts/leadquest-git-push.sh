#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"

git push "$@"
"$ROOT/scripts/leadquest-record-push-marker.sh"

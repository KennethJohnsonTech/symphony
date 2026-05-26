#!/usr/bin/env bash
set -euo pipefail

ROOT="/Users/kennethjohnson/code/symphony"
ELIXIR_DIR="$ROOT/elixir"
WORKFLOW="$ROOT/leadquest-review-pilot.WORKFLOW.md"

export PATH="/Users/kennethjohnson/.local/bin:/Users/kennethjohnson/.npm-global/bin:/opt/homebrew/bin:/opt/homebrew/sbin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin:/Applications/Codex.app/Contents/Resources:${PATH:-}"

source "$ROOT/scripts/leadquest-symphony-env.sh"
require_linear_api_key

"$ROOT/scripts/leadquest-symphony-healthcheck.sh"

cd "$ELIXIR_DIR"
mise exec -- mix escript.build
exec mise exec -- ./bin/symphony \
  --i-understand-that-this-will-be-running-without-the-usual-guardrails \
  "$WORKFLOW" \
  --port 4040

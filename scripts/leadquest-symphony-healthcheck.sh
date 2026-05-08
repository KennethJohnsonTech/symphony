#!/usr/bin/env bash
set -euo pipefail

ROOT="/Users/kennethjohnson/code/symphony"
ELIXIR_DIR="$ROOT/elixir"
WORKFLOW="$ROOT/leadquest-review-pilot.WORKFLOW.md"
CODEX_BIN="/Applications/Codex.app/Contents/Resources/codex"

source "$ROOT/scripts/leadquest-symphony-env.sh"

fail() {
  printf 'FAIL: %s\n' "$*" >&2
  exit 1
}

pass() {
  printf 'OK: %s\n' "$*"
}

[ -f "$WORKFLOW" ] || fail "missing workflow: $WORKFLOW"
pass "workflow exists"

if rg -n 'lin_api_[A-Za-z0-9]+' "$WORKFLOW" >/dev/null; then
  fail "workflow contains a literal Linear token"
fi
pass "workflow uses env/keychain token reference"

require_linear_api_key
pass "Linear API key available from ${LINEAR_KEYCHAIN_SERVICE_RESOLVED:-process env}"

linear_response="$(
  curl -sS --fail \
    -H "Authorization: $LINEAR_API_KEY" \
    -H "Content-Type: application/json" \
    --data '{"query":"query { viewer { id name } }"}' \
    https://api.linear.app/graphql
)"
if printf '%s' "$linear_response" | rg '"errors"' >/dev/null; then
  fail "Linear auth query returned errors"
fi
pass "Linear auth query succeeded"

[ -x "$CODEX_BIN" ] || fail "missing executable Codex app binary: $CODEX_BIN"
codex_version="$("$CODEX_BIN" --version)"
recommended_codex_version="${LEADQUEST_RECOMMENDED_CODEX_VERSION:-0.128.0-alpha.1}"
case "$codex_version" in
  *"$recommended_codex_version"*) pass "Codex binary version matches recommended version: $codex_version" ;;
  *) printf 'WARN: Codex version differs from recommended %s: %s\n' "$recommended_codex_version" "$codex_version" ;;
esac

"$CODEX_BIN" app-server --help >/dev/null
pass "Codex app-server starts"

command -v gh >/dev/null 2>&1 || fail "gh CLI missing"
gh auth status >/dev/null 2>&1 || fail "gh CLI not authenticated"
gh repo view airfive-leadquest/leadquest-v3 --json nameWithOwner,defaultBranchRef >/dev/null
pass "GitHub gh publish path available"

[ -x "$ROOT/scripts/leadquest-bootstrap-issue-branch.sh" ] || fail "LeadQuest branch bootstrap script is not executable"
[ -x "$ROOT/scripts/leadquest-pr-handoff-check.sh" ] || fail "LeadQuest PR handoff check script is not executable"
[ -x "$ROOT/scripts/leadquest-record-push-marker.sh" ] || fail "LeadQuest push marker script is not executable"
[ -x "$ROOT/scripts/leadquest-git-push.sh" ] || fail "LeadQuest git push wrapper script is not executable"
pass "LeadQuest bootstrap, push marker, git push wrapper, and handoff gate scripts are executable"

cd "$ELIXIR_DIR"
symphony_probe="$(mise exec -- ./bin/symphony 2>&1 || true)"
if ! printf '%s' "$symphony_probe" | rg 'Symphony implementation|Usage: symphony' >/dev/null; then
  fail "Symphony CLI did not print expected preview/usage output"
fi
pass "Symphony CLI available"

if curl -sS --max-time 2 http://127.0.0.1:4040/api/v1/state >/dev/null 2>&1; then
  pass "Symphony dashboard API reachable at :4040"
else
  printf 'WARN: Symphony dashboard API is not currently running at :4040; no tickets will move until the runner is started\n'
fi

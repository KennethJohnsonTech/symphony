#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
TMPDIR="$(mktemp -d)"
trap 'rm -rf "$TMPDIR"' EXIT

origin="$TMPDIR/origin.git"
workspace="$TMPDIR/workspace"

git init --bare "$origin" >/dev/null
git init "$workspace" >/dev/null
git -C "$workspace" config user.email "test@example.com"
git -C "$workspace" config user.name "Test User"
git -C "$workspace" switch -c codex/test-marker >/dev/null

printf 'hello\n' > "$workspace/README.md"
git -C "$workspace" add README.md
git -C "$workspace" commit -m "test marker push" >/dev/null
git -C "$workspace" remote add origin "$origin"

head="$(git -C "$workspace" rev-parse HEAD)"
before="$(date +%s)"

(
  cd "$workspace"
  "$ROOT/scripts/leadquest-git-push.sh" -u origin codex/test-marker >/dev/null
)

after="$(date +%s)"
marker="$workspace/.git/symphony-push-markers/$head.pushed_at"

if [ ! -f "$marker" ]; then
  echo "expected push marker to exist at $marker" >&2
  exit 1
fi

marker_epoch="$(cat "$marker")"

if [ "$marker_epoch" -lt "$before" ] || [ "$marker_epoch" -gt "$after" ]; then
  echo "expected marker timestamp $marker_epoch to be between $before and $after" >&2
  exit 1
fi

remote_head="$(git -C "$workspace" rev-parse origin/codex/test-marker)"
if [ "$remote_head" != "$head" ]; then
  echo "expected pushed remote $remote_head to match local head $head" >&2
  exit 1
fi

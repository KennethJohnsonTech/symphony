#!/usr/bin/env bash
set -euo pipefail

command -v git >/dev/null 2>&1 || exit 0

if ! git rev-parse --is-inside-work-tree >/dev/null 2>&1; then
  exit 0
fi

branch="$(git branch --show-current)"
[ -n "$branch" ] || exit 0

upstream="$(git rev-parse --abbrev-ref --symbolic-full-name '@{u}' 2>/dev/null || true)"
if [ -z "$upstream" ] && git show-ref --verify --quiet "refs/remotes/origin/${branch}"; then
  upstream="refs/remotes/origin/${branch}"
fi
[ -n "$upstream" ] || exit 0
git fetch --quiet origin "+refs/heads/${branch}:refs/remotes/origin/${branch}" || true

head="$(git rev-parse HEAD)"
upstream_head="$(git rev-parse "$upstream" 2>/dev/null || true)"
[ "$head" = "$upstream_head" ] || exit 0

git_dir="$(git rev-parse --git-dir)"
case "$git_dir" in
  /*) ;;
  *) git_dir="$(pwd)/$git_dir" ;;
esac

marker_dir="$git_dir/symphony-push-markers"
marker_path="$marker_dir/$head.pushed_at"

mkdir -p "$marker_dir"
[ -f "$marker_path" ] || date +%s > "$marker_path"

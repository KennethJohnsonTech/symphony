#!/usr/bin/env bash
set -euo pipefail

fail() {
  printf 'FAIL: %s\n' "$*" >&2
  exit 1
}

command -v git >/dev/null 2>&1 || fail "git is required"
command -v gh >/dev/null 2>&1 || fail "gh is required"
command -v ruby >/dev/null 2>&1 || fail "ruby is required"

git rev-parse --is-inside-work-tree >/dev/null 2>&1 || fail "workspace is not a git worktree"

status="$(git status --porcelain)"
if [ -n "$status" ]; then
  printf '%s\n' "$status" >&2
  fail "workspace has uncommitted changes"
fi

branch="$(git branch --show-current)"
[ -n "$branch" ] || fail "workspace is not on a named branch"

upstream="$(git rev-parse --abbrev-ref --symbolic-full-name '@{u}' 2>/dev/null || true)"
[ -n "$upstream" ] || fail "branch ${branch} has no upstream"

git fetch --quiet origin "$branch" || true

head="$(git rev-parse HEAD)"
upstream_head="$(git rev-parse "$upstream")"
if [ "$head" != "$upstream_head" ]; then
  fail "local HEAD ${head} does not match upstream ${upstream} ${upstream_head}"
fi

pr_json="$(gh pr view "$branch" --repo airfive-leadquest/leadquest-v3 --json number,url,headRefOid,statusCheckRollup)"
pr_number="$(printf '%s' "$pr_json" | ruby -rjson -e 'puts JSON.parse(STDIN.read).fetch("number")')"
pr_url="$(printf '%s' "$pr_json" | ruby -rjson -e 'puts JSON.parse(STDIN.read).fetch("url")')"
pr_head="$(printf '%s' "$pr_json" | ruby -rjson -e 'puts JSON.parse(STDIN.read).fetch("headRefOid")')"

if [ "$pr_head" != "$head" ]; then
  fail "PR #${pr_number} head ${pr_head} does not match local HEAD ${head}"
fi

if ! printf '%s' "$pr_json" | ruby -rjson -e '
  pr = JSON.parse(STDIN.read)
  checks = pr.fetch("statusCheckRollup", [])
  bad = []
  checks.each do |check|
    case check["__typename"]
    when "CheckRun"
      status = check["status"]
      conclusion = check["conclusion"]
      name = check["name"]
      if status != "COMPLETED" || conclusion != "SUCCESS"
        bad << "#{name}: status=#{status} conclusion=#{conclusion}"
      end
    when "StatusContext"
      state = check["state"]
      context = check["context"]
      if state != "SUCCESS"
        bad << "#{context}: state=#{state}"
      end
    end
  end

  unless bad.empty?
    warn bad.join("\n")
    exit 1
  end
'; then
  fail "PR #${pr_number} has pending or failing checks"
fi

threads_json="$(
  gh api graphql \
    -f owner='airfive-leadquest' \
    -f repo='leadquest-v3' \
    -F number="$pr_number" \
    -f query='query($owner:String!,$repo:String!,$number:Int!){repository(owner:$owner,name:$repo){pullRequest(number:$number){reviewThreads(first:100){nodes{id isResolved isOutdated path line comments(first:1){nodes{body url}}}}}}}'
)"

if ! printf '%s' "$threads_json" | ruby -rjson -e '
  payload = JSON.parse(STDIN.read)
  threads = payload.dig("data", "repository", "pullRequest", "reviewThreads", "nodes") || []
  unresolved = threads.reject { |thread| thread["isResolved"] || thread["isOutdated"] }
  unless unresolved.empty?
    unresolved.each do |thread|
      comment = thread.dig("comments", "nodes", 0) || {}
      warn "#{thread["id"]} #{thread["path"]}:#{thread["line"] || "?"} #{comment["url"]}"
    end
    exit 1
  end
'; then
  fail "PR #${pr_number} has unresolved actionable review threads"
fi

printf 'OK: %s is ready for handoff at %s (%s)\n' "$pr_url" "$head" "$branch"

#!/usr/bin/env bash
set -euo pipefail

fail() {
  printf 'FAIL: %s\n' "$*" >&2
  exit 1
}

command -v git >/dev/null 2>&1 || fail "git is required"
command -v gh >/dev/null 2>&1 || fail "gh is required"
command -v ruby >/dev/null 2>&1 || fail "ruby is required"

codex_review_quiet_seconds="${LEADQUEST_PR_CODEX_REVIEW_QUIET_SECONDS:-900}"
codex_review_wait_timeout_seconds="${LEADQUEST_PR_CODEX_REVIEW_WAIT_TIMEOUT_SECONDS:-1200}"
codex_review_poll_seconds="${LEADQUEST_PR_CODEX_REVIEW_POLL_SECONDS:-30}"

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

pr_json="$(gh pr view "$branch" --repo airfive-leadquest/leadquest-v3 --json number,url,headRefOid,statusCheckRollup,reviews,commits)"
pr_number="$(printf '%s' "$pr_json" | ruby -rjson -e 'puts JSON.parse(STDIN.read).fetch("number")')"
pr_url="$(printf '%s' "$pr_json" | ruby -rjson -e 'puts JSON.parse(STDIN.read).fetch("url")')"
pr_head="$(printf '%s' "$pr_json" | ruby -rjson -e 'puts JSON.parse(STDIN.read).fetch("headRefOid")')"

if [ "$pr_head" != "$head" ]; then
  fail "PR #${pr_number} head ${pr_head} does not match local HEAD ${head}"
fi

wait_for_codex_review_or_quiet_period() {
  local started_at now elapsed review_status
  started_at="$(date +%s)"

  while true; do
    pr_json="$(gh pr view "$branch" --repo airfive-leadquest/leadquest-v3 --json number,url,headRefOid,statusCheckRollup,reviews,commits)"
    pr_head="$(printf '%s' "$pr_json" | ruby -rjson -e 'puts JSON.parse(STDIN.read).fetch("headRefOid")')"

    if [ "$pr_head" != "$head" ]; then
      fail "PR #${pr_number} head changed from ${head} to ${pr_head}; rerun from the latest branch state"
    fi

    review_status="$(
      printf '%s' "$pr_json" | ruby -rjson -rtime -e '
        pr = JSON.parse(STDIN.read)
        head = pr.fetch("headRefOid")
        head_prefix = head[0, 10]
        quiet_seconds = Integer(ARGV.fetch(0))
        commits = pr.fetch("commits", [])
        head_commit = commits.find { |commit| commit["oid"] == head } || commits.last || {}
        committed_at = head_commit["committedDate"] || head_commit["authoredDate"]
        age_seconds = committed_at ? (Time.now.utc - Time.parse(committed_at)).to_i : 0

        codex_review = pr.fetch("reviews", []).any? do |review|
          author = review.dig("author", "login").to_s
          reviewed_oid = review.dig("commit", "oid").to_s
          body = review["body"].to_s
          author == "chatgpt-codex-connector" &&
            (reviewed_oid == head || body.include?(head_prefix))
        end

        if codex_review
          puts "reviewed"
        elsif age_seconds >= quiet_seconds
          puts "quiet:#{age_seconds}"
        else
          puts "waiting:#{quiet_seconds - age_seconds}"
        end
      ' "$codex_review_quiet_seconds"
    )"

    case "$review_status" in
      reviewed)
        printf 'OK: GitHub Codex reviewed current head %s\n' "$head"
        return 0
        ;;
      quiet:*)
        printf 'OK: no GitHub Codex review found for current head %s, but quiet period elapsed (%ss >= %ss)\n' \
          "$head" "${review_status#quiet:}" "$codex_review_quiet_seconds"
        return 0
        ;;
      waiting:*)
        now="$(date +%s)"
        elapsed=$((now - started_at))
        if [ "$elapsed" -ge "$codex_review_wait_timeout_seconds" ]; then
          fail "timed out waiting for GitHub Codex review or quiet period on ${head}"
        fi

        printf 'Waiting for GitHub Codex review or quiet period on %s (%ss remaining, elapsed %ss/%ss)\n' \
          "$head" "${review_status#waiting:}" "$elapsed" "$codex_review_wait_timeout_seconds"
        sleep "$codex_review_poll_seconds"
        ;;
      *)
        fail "unexpected Codex review stabilization status: ${review_status}"
        ;;
    esac
  done
}

wait_for_codex_review_or_quiet_period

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

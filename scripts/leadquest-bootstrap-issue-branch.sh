#!/usr/bin/env bash
set -euo pipefail

issue_identifier="${1:?issue identifier required}"

if [ -z "${LINEAR_API_KEY:-}" ]; then
  echo "LINEAR_API_KEY is required to bootstrap ${issue_identifier}" >&2
  exit 1
fi

payload="$(
  curl -fsS \
    -H "Authorization: ${LINEAR_API_KEY}" \
    -H "Content-Type: application/json" \
    https://api.linear.app/graphql \
    --data-binary @- <<JSON
{"query":"query(\$id:String!){ issue(id:\$id){ description attachments{ nodes{ url title } } } }","variables":{"id":"${issue_identifier}"}}
JSON
)"

issue_text="$(
  printf '%s' "$payload" | ruby -rjson -e '
    data = JSON.parse(STDIN.read).fetch("data").fetch("issue")
    puts data["description"].to_s
    data.dig("attachments", "nodes").to_a.each do |attachment|
      puts attachment["url"].to_s
      puts attachment["title"].to_s
    end
  '
)"

branch="$(
  printf '%s\n' "$issue_text" |
    ruby -ne 'if $_ =~ /^\s*Branch:\s*`?([^`\s]+)`?\s*$/i then puts $1; exit end'
)"

if [ -z "$branch" ]; then
  pr_url="$(
    printf '%s\n' "$issue_text" |
      ruby -ne 'if $_ =~ %r{https://github\.com/airfive-leadquest/leadquest-v3/pull/(\d+)} then puts $1; exit end'
  )"

  if [ -n "$pr_url" ]; then
    branch="$(gh pr view "$pr_url" --repo airfive-leadquest/leadquest-v3 --json headRefName --jq .headRefName)"
  fi
fi

if [ -n "$branch" ]; then
  echo "Bootstrapping ${issue_identifier} from PR branch ${branch}"
  git fetch --depth 1 origin "+refs/heads/${branch}:refs/remotes/origin/${branch}"
  if git show-ref --verify --quiet "refs/heads/${branch}"; then
    git switch "$branch"
    git reset --hard "origin/${branch}"
  else
    git switch --track -c "$branch" "origin/${branch}"
  fi
  git branch --set-upstream-to "origin/${branch}" "$branch"
else
  branch="codex/symphony-${issue_identifier}"
  echo "No PR branch found for ${issue_identifier}; creating ${branch}"
  git switch -c "$branch"
fi

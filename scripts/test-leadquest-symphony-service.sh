#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SERVICE_SCRIPT="$ROOT/scripts/leadquest-symphony-service.sh"
TMP_DIR="$(mktemp -d "${TMPDIR:-/tmp}/leadquest-symphony-service-test.XXXXXX")"
trap 'rm -rf "$TMP_DIR"' EXIT

fail() {
  printf 'FAIL: %s\n' "$*" >&2
  exit 1
}

assert_contains() {
  local file="$1"
  local expected="$2"

  if ! grep -Fq "$expected" "$file"; then
    printf 'Expected to find %s in %s\n' "$expected" "$file" >&2
    sed -n '1,220p' "$file" >&2
    exit 1
  fi
}

[ -x "$SERVICE_SCRIPT" ] || fail "missing executable service helper: $SERVICE_SCRIPT"

plist="$TMP_DIR/com.leadquest.symphony.plist"
log_dir="$TMP_DIR/logs"

LEADQUEST_SYMPHONY_PLIST_PATH="$plist" \
LEADQUEST_SYMPHONY_LOG_DIR="$log_dir" \
  "$SERVICE_SCRIPT" write-plist >/dev/null

[ -f "$plist" ] || fail "plist was not written"
/usr/bin/plutil -lint "$plist" >/dev/null

assert_contains "$plist" "<string>com.leadquest.symphony</string>"
assert_contains "$plist" "<string>$ROOT/scripts/start-leadquest-symphony.sh</string>"
assert_contains "$plist" "<key>KeepAlive</key>"
assert_contains "$plist" "<true/>"
assert_contains "$plist" "<key>RunAtLoad</key>"
assert_contains "$plist" "<string>$ROOT</string>"
assert_contains "$plist" "<string>$log_dir/leadquest-symphony.out.log</string>"
assert_contains "$plist" "<string>$log_dir/leadquest-symphony.err.log</string>"
assert_contains "$plist" "/opt/homebrew/bin"

printf 'OK: LeadQuest Symphony LaunchAgent plist generation works\n'

#!/usr/bin/env bash
set -euo pipefail

ROOT="${LEADQUEST_SYMPHONY_ROOT:-/Users/kennethjohnson/code/symphony}"
LABEL="${LEADQUEST_SYMPHONY_LABEL:-com.leadquest.symphony}"
DOMAIN="${LEADQUEST_SYMPHONY_LAUNCHD_DOMAIN:-gui/$(id -u)}"
TARGET="$DOMAIN/$LABEL"
PLIST_PATH="${LEADQUEST_SYMPHONY_PLIST_PATH:-$HOME/Library/LaunchAgents/$LABEL.plist}"
LOG_DIR="${LEADQUEST_SYMPHONY_LOG_DIR:-$HOME/Library/Logs/LeadQuest}"
STATE_URL="${LEADQUEST_SYMPHONY_STATE_URL:-http://127.0.0.1:4040/api/v1/state}"
DASHBOARD_URL="${LEADQUEST_SYMPHONY_DASHBOARD_URL:-http://127.0.0.1:4040/}"
START_SCRIPT="$ROOT/scripts/start-leadquest-symphony.sh"
PATH_FOR_LAUNCHD="${LEADQUEST_SYMPHONY_PATH:-/Users/kennethjohnson/.local/bin:/Users/kennethjohnson/.npm-global/bin:/opt/homebrew/bin:/opt/homebrew/sbin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin:/Applications/Codex.app/Contents/Resources}"

fail() {
  printf 'FAIL: %s\n' "$*" >&2
  exit 1
}

xml_escape() {
  printf '%s' "$1" |
    sed \
      -e 's/&/\&amp;/g' \
      -e 's/</\&lt;/g' \
      -e 's/>/\&gt;/g' \
      -e 's/"/\&quot;/g' \
      -e "s/'/\&apos;/g"
}

write_plist() {
  [ -x "$START_SCRIPT" ] || fail "missing executable Symphony start script: $START_SCRIPT"

  mkdir -p "$(dirname "$PLIST_PATH")" "$LOG_DIR"

  local escaped_label escaped_start_script escaped_root escaped_stdout escaped_stderr escaped_path
  escaped_label="$(xml_escape "$LABEL")"
  escaped_start_script="$(xml_escape "$START_SCRIPT")"
  escaped_root="$(xml_escape "$ROOT")"
  escaped_stdout="$(xml_escape "$LOG_DIR/leadquest-symphony.out.log")"
  escaped_stderr="$(xml_escape "$LOG_DIR/leadquest-symphony.err.log")"
  escaped_path="$(xml_escape "$PATH_FOR_LAUNCHD")"

  cat >"$PLIST_PATH" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>Label</key>
  <string>$escaped_label</string>
  <key>ProgramArguments</key>
  <array>
    <string>$escaped_start_script</string>
  </array>
  <key>WorkingDirectory</key>
  <string>$escaped_root</string>
  <key>EnvironmentVariables</key>
  <dict>
    <key>PATH</key>
    <string>$escaped_path</string>
  </dict>
  <key>RunAtLoad</key>
  <true/>
  <key>KeepAlive</key>
  <true/>
  <key>StandardOutPath</key>
  <string>$escaped_stdout</string>
  <key>StandardErrorPath</key>
  <string>$escaped_stderr</string>
</dict>
</plist>
EOF

  /usr/bin/plutil -lint "$PLIST_PATH" >/dev/null
  printf 'Wrote LaunchAgent plist: %s\n' "$PLIST_PATH"
}

print_recent_logs() {
  local log_file

  for log_file in "$LOG_DIR/leadquest-symphony.err.log" "$LOG_DIR/leadquest-symphony.out.log"; do
    if [ -f "$log_file" ]; then
      printf '\n--- %s ---\n' "$log_file" >&2
      tail -n 80 "$log_file" >&2 || true
    fi
  done
}

bootout_if_loaded() {
  if /bin/launchctl print "$TARGET" >/dev/null 2>&1; then
    /bin/launchctl bootout "$TARGET" >/dev/null 2>&1 || true
  fi
}

install_service() {
  write_plist
  bootout_if_loaded
  /bin/launchctl bootstrap "$DOMAIN" "$PLIST_PATH"
  /bin/launchctl enable "$TARGET" >/dev/null 2>&1 || true
  printf 'Installed LaunchAgent service: %s\n' "$TARGET"
}

dashboard_ready() {
  /usr/bin/curl -sS --max-time 2 "$STATE_URL" >/dev/null 2>&1
}

wait_for_stable_dashboard() {
  local required_polls="${LEADQUEST_SYMPHONY_STABLE_POLLS:-3}"
  local max_attempts="${LEADQUEST_SYMPHONY_STABLE_ATTEMPTS:-30}"
  local sleep_seconds="${LEADQUEST_SYMPHONY_STABLE_SLEEP_SECONDS:-2}"
  local successes=0
  local attempt

  for attempt in $(seq 1 "$max_attempts"); do
    if dashboard_ready; then
      successes=$((successes + 1))
      if [ "$successes" -ge "$required_polls" ]; then
        printf 'Symphony dashboard stable: %s\n' "$DASHBOARD_URL"
        return 0
      fi
    else
      successes=0
    fi

    if ! /bin/launchctl print "$TARGET" >/dev/null 2>&1; then
      printf 'Symphony LaunchAgent is not loaded while waiting for dashboard.\n' >&2
      print_recent_logs
      return 1
    fi

    sleep "$sleep_seconds"
  done

  printf 'Timed out waiting for stable Symphony dashboard at %s\n' "$STATE_URL" >&2
  /bin/launchctl print "$TARGET" >&2 || true
  print_recent_logs
  return 1
}

start_service() {
  install_service
  /bin/launchctl kickstart -kp "$TARGET" >/dev/null
  wait_for_stable_dashboard
}

stop_service() {
  bootout_if_loaded
  printf 'Stopped LaunchAgent service if loaded: %s\n' "$TARGET"
}

status_service() {
  printf 'Service target: %s\n' "$TARGET"
  printf 'Plist path: %s\n' "$PLIST_PATH"

  if /bin/launchctl print "$TARGET"; then
    :
  else
    printf 'LaunchAgent is not loaded.\n' >&2
  fi

  if /usr/bin/curl -sS --max-time 2 "$STATE_URL"; then
    printf '\n'
  else
    printf 'Dashboard API is not reachable: %s\n' "$STATE_URL" >&2
    return 1
  fi
}

usage() {
  cat <<EOF
Usage: $(basename "$0") <command>

Commands:
  write-plist  Write and validate the LaunchAgent plist only
  install      Write, validate, and bootstrap the LaunchAgent
  start        Install/kickstart the LaunchAgent and wait for stable dashboard
  stop         Boot out the LaunchAgent if loaded
  restart      Stop, then start the LaunchAgent
  status       Print launchctl state and dashboard JSON
EOF
}

case "${1:-}" in
  write-plist)
    write_plist
    ;;
  install)
    install_service
    ;;
  start)
    start_service
    ;;
  stop)
    stop_service
    ;;
  restart)
    stop_service
    start_service
    ;;
  status)
    status_service
    ;;
  *)
    usage >&2
    exit 2
    ;;
esac

#!/usr/bin/env bash
set -euo pipefail

# private_relay_watch.sh
# Checks whether iCloud Private Relay appears enabled and notifies the logged-in GUI user

LOG="$HOME/Library/Logs/private_relay_watch.log"
STATE_FILE="$HOME/.private_relay_watch_state"
ENABLED_SIGNALS=()

mkdir -p "$(dirname "$LOG")"

log() {
  local ts
  ts="$(date '+%Y-%m-%d %H:%M:%S')"
  printf "[%s] %s\n" "$ts" "$*" | tee -a "$LOG" >/dev/null
}

add_signal() {
  local msg="$1"
  ENABLED_SIGNALS+=("$msg")
}

# Generic helper: run a command (first arg) with rest args and grep for private relay
check_cmd_for_private_relay() {
  local cmd="$1"; shift || true
  if command -v "$cmd" >/dev/null 2>&1; then
    if "$cmd" "$@" 2>/dev/null | grep -qiE 'private[ -]?relay'; then
      add_signal "$cmd: Private Relay listed"
    fi
  fi
}

check_networkextensionsctl() { check_cmd_for_private_relay networkextensionsctl list; }
check_systemextensions()  { check_cmd_for_private_relay systemextensionsctl list; }

check_mobileme_plist() {
  local MM="$HOME/Library/Preferences/MobileMeAccounts.plist"
  local PB="/usr/libexec/PlistBuddy"
  if [ -f "$MM" ] && [ -x "$PB" ]; then
    # Defensive: ignore errors when keys don't exist
    if "$PB" -c "Print :PrivateRelayEnabled" "$MM" 2>/dev/null | grep -qiE '^(1|true)$'; then
      add_signal "MobileMeAccounts.plist: PrivateRelayEnabled=1"
    fi
    if "$PB" -c "Print :Services:PrivateRelay:Enabled" "$MM" 2>/dev/null | grep -qiE '^(1|true)$'; then
      add_signal "MobileMeAccounts.plist: Services:PrivateRelay:Enabled=1"
    fi
  fi
}

# Notify the user reliably where possible. Uses launchctl asuser when available.
notify_user() {
  local title="$1"
  local message="$2"
  local subtitle="${3-}"

  # Always log the notification intent
  log "NOTIFY: $title - $subtitle - $message"

  # If osascript missing, skip
  if ! command -v /usr/bin/osascript >/dev/null 2>&1; then
    log "osascript not available; cannot deliver GUI notification."
    return 1
  fi

  # Determine console user (the GUI session owner)
  local gu
  gu="$(stat -f %Su /dev/console 2>/dev/null || true)"
  if [ -z "$gu" ]; then
    # Fallback to current user
    gu="$(id -un)"
  fi

  local gu_uid
  gu_uid="$(id -u "$gu" 2>/dev/null || echo "")"

  # Build the osascript expression safely
  # Use double quotes around message/title/subtitle in AppleScript
  local osacmd
  if [ -n "$subtitle" ]; then
    osacmd="display notification \"${message}\" with title \"${title}\" subtitle \"${subtitle}\""
  else
    osacmd="display notification \"${message}\" with title \"${title}\""
  fi

  # Try to deliver it in the GUI session. Prefer launchctl asuser if available.
  if command -v launchctl >/dev/null 2>&1 && [ -n "$gu_uid" ]; then
    # launchctl asuser <uid> <cmd> runs the command in the user's session
    launchctl asuser "$gu_uid" /usr/bin/osascript -e "$osacmd" >/dev/null 2>&1 || {
      log "notification via launchctl asuser failed"
      return 1
    }
  else
    # If we're already the console user, calling osascript directly should work
    if [ "$(id -un)" = "$gu" ]; then
      /usr/bin/osascript -e "$osacmd" >/dev/null 2>&1 || {
        log "notification via osascript failed"
        return 1
      }
    else
      # Last resort: attempt sudo -u (may require privileges) then log if that fails
      if command -v sudo >/dev/null 2>&1; then
        sudo -u "$gu" /usr/bin/osascript -e "$osacmd" >/dev/null 2>&1 || {
          log "notification via sudo -u failed; skipping GUI notify"
          return 1
        }
      else
        log "no mechanism available to deliver GUI notification to $gu"
        return 1
      fi
    fi
  fi
  return 0
}

# Read previous state (enabled/disabled)
read_prev_state() {
  if [ -f "$STATE_FILE" ]; then
    cat "$STATE_FILE" 2>/dev/null || true
  else
    echo "unknown"
  fi
}

write_state() {
  local s="$1"
  printf "%s" "$s" > "$STATE_FILE"
}

# Run checks
check_networkextensionsctl
check_systemextensions
check_mobileme_plist

if (( ${#ENABLED_SIGNALS[@]} > 0 )); then
  log "iCloud Private Relay appears ENABLED. Signals:"
  for s in "${ENABLED_SIGNALS[@]}"; do
    log "  - $s"
  done

  local prev
  prev="$(read_prev_state)"
  if [ "$prev" != "enabled" ]; then
    # Only notify when state changed to enabled
    notify_user "Network Warning" \
      "Private Relay appears enabled. This can break intranet/Zscaler DNS. Disable in System Settings → Apple ID → iCloud → Private Relay." \
      "Disable iCloud Private Relay"
    write_state "enabled"
  else
    log "Already notified previously; skipping repeat notification."
  fi
  exit 1
else
  log "Private Relay not detected."
  # If previously enabled, notify that it's now disabled
  local prev
  prev="$(read_prev_state)"
  if [ "$prev" = "enabled" ]; then
    notify_user "Network Notice" "Private Relay appears DISABLED or no longer detected." "Private Relay disabled"
  fi
  write_state "disabled"
  exit 0
fi

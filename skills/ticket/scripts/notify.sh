#!/usr/bin/env bash
# notify.sh <event> <KEY|-> <message>     send a notification
# notify.sh stop|notification             hook mode: hook JSON on stdin
#
# Events: waiting-plan, waiting-review, waiting-pr-review, question, blocked, pr-opened,
#         plus started, done and info (used by the watcher and wrap-up).
# Methods (notify.methods, default ["slack-dm", "os"]):
#   slack-dm  a DM to yourself via SLACK_USER_TOKEN (skipped if no token)
#   os        desktop notification
# The same event + message for the same ticket is not sent twice in a row.
# Never fails the caller: problems go to stderr and notify.log, exit 0.
# WF_DRY_RUN=1 prints what would be sent instead.
#
# Hook mode: the Stop hook reads the agent's last line
#   "Status: <event> <KEY> <message>"  (see SKILL.md)
# so waiting events can't be forgotten. The Notification hook covers
# permission prompts.
set -uo pipefail
. "$(cd "$(dirname "$0")" && pwd)/lib.sh"

EVENTS=" waiting-plan waiting-review waiting-pr-review waiting-queries waiting-report question blocked pr-opened started done info "
state="$(wf_state_dir)"
mkdir -p "$state/notify-last" 2>/dev/null || true

note_failure() {
  info "notify: $*"
  printf '%s %s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$*" >> "$state/notify.log" 2>/dev/null || true
}

send_slack_dm() { # send_slack_dm <text>
  local me out
  load_env
  [ -n "${SLACK_USER_TOKEN:-}" ] || return 0   # Slack not set up: skip quietly
  if [ "${WF_DRY_RUN:-}" = "1" ]; then
    printf 'slack-dm: %s\n' "$1"
    return 0
  fi
  # slack_api exits on failure; keep that inside subshells.
  if ! me="$( (slack_api auth.test | jq -r '.user_id') 2>&1)"; then
    note_failure "slack-dm failed: $(printf '%s' "$me" | tail -n 1)"
    return 0
  fi
  if ! out="$( (slack_api chat.postMessage "$(jq -cn --arg c "$me" --arg t "$1" '{channel: $c, text: $t}')" >/dev/null) 2>&1)"; then
    note_failure "slack-dm failed: $(printf '%s' "$out" | tail -n 1)"
  fi
  return 0
}

# send <event> <KEY|-> <message>
send() {
  local event="$1" key="$2" msg="$3" title last methods m
  case "$EVENTS" in *" $event "*) ;; *) note_failure "unknown event '$event'"; return 0 ;; esac
  [ "$(cfg .notify.enabled)" != "false" ] || return 0
  msg="$(printf '%s' "$msg" | tr '\n' ' ' | mask_emails | cut -c1-200)"

  # No repeats: the same event + message for this ticket twice in a row.
  last="$state/notify-last/${key:--}"
  [ "$(cat "$last" 2>/dev/null)" != "$event|$msg" ] || return 0
  if [ "${WF_DRY_RUN:-}" != "1" ] || [ "${WF_DRY_RUN_RECORD:-}" = "1" ]; then
    printf '%s' "$event|$msg" > "$last" 2>/dev/null || true
  fi

  case "$event" in
    waiting-plan|waiting-review|waiting-pr-review|waiting-queries|waiting-report) title="$key waiting" ;;
    pr-opened) title="$key PR opened" ;;
    *) title="$key $event" ;;
  esac
  [ "$key" != "-" ] || title="ticket: $event"

  methods="$(jq -r '(.notify.methods // ["slack-dm", "os"]) | .[]' "$WF_CONFIG" 2>/dev/null)"
  for m in $methods; do
    case "$m" in
      os) desktop_notify "$title" "$msg" ;;
      slack-dm) send_slack_dm "$title: $msg" ;;
      *) note_failure "unknown notify method '$m'" ;;
    esac
  done
  return 0
}

case "${1:-}" in
  stop)
    input="$(cat)"
    last_msg="$(jq -r '.last_assistant_message // ""' <<<"$input" 2>/dev/null)"
    # The last "Status:" line, markdown stripped.
    line="$(printf '%s\n' "$last_msg" | sed -E 's/^[[:space:]>*_`]*//; s/[*_`]+//g' \
      | grep -iE '^status:' | tail -n 1 | sed -E 's/^[Ss][Tt][Aa][Tt][Uu][Ss]:[[:space:]]*//')"
    event="$(printf '%s' "$line" | awk '{print $1}')"
    case "$EVENTS" in
      *" $event "*)
        rest="$(printf '%s' "$line" | cut -s -d' ' -f2-)"
        key="$(printf '%s' "$rest" | awk '{print $1}')"
        if valid_key "$key"; then rest="$(printf '%s' "$rest" | cut -s -d' ' -f2-)"; else key="-"; fi
        # The watcher reads the status: waiting is not running (no run limit).
        if [ "$key" != "-" ]; then
          case "$event" in
            waiting-plan|waiting-review|waiting-pr-review|waiting-queries|waiting-report|blocked) set_ticket_status "$key" "$event" 2>/dev/null || true ;;
            question) set_ticket_status "$key" waiting-question 2>/dev/null || true ;;
          esac
        fi
        send "$event" "$key" "$rest"
        ;;
      *)
        # No structured status line: still say the session is waiting.
        body="${line:-$(printf '%s\n' "$last_msg" | sed -E 's/^[#>*_[:space:]]+//' | grep -v '^[[:space:]]*$' | head -n 1)}"
        send question "-" "${body:-waiting for you}"
        ;;
    esac
    ;;
  notification)
    input="$(cat)"
    send question "-" "$(jq -r '.message // "Claude needs your attention"' <<<"$input" 2>/dev/null)"
    ;;
  *)
    if [ $# -lt 3 ]; then
      echo "notify.sh: usage: notify.sh <event> <KEY|-> <message> | notify.sh stop|notification" >&2
      exit 0
    fi
    send "$1" "$2" "$3"
    ;;
esac
exit 0

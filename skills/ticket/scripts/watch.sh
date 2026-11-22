#!/usr/bin/env bash
# watch.sh              check for In Progress tickets every watch.intervalMinutes
# watch.sh --once       check once (what launchd runs)
# watch.sh install      macOS: keep the watch loop running via launchd
# watch.sh uninstall    macOS: remove the launchd job
# watch.sh status       show the launchd job and the last log lines
#
# Each pass:
#   - records PR outcomes, removes worktrees of tickets whose PRs are all
#     merged/closed (kept, with a notification, if anything is unpushed),
#   - stops sessions that have been *running* (not waiting on the developer) longer than
#     watch.maxRunMinutes,
#   - then, unless a PAUSE file exists in the skill folder, starts "new"
#     tickets from pending.sh in their own terminal window, up to
#     watch.maxConcurrent live sessions, each ticket at most once.
# Never started: a ticket with a live session (per-ticket lock), a
# "branch-exists" ticket (you may be on it by hand; one notification), and a
# ticket that fails pre-flight (credentials, base branch, the skip label, no
# context). A blocked ticket gets one notification and is retried only when it
# changes in Jira or the developer runs `ticket <KEY>` themselves.
# WF_DRY_RUN=1 prints what would happen instead of opening windows.
set -euo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
. "$here/lib.sh"

state="$(wf_state_dir)"
mkdir -p "$state"
handled="$state/watch-handled"     # keys already started or notified, one per line
lastErr="$state/watch-last-error"
touch "$handled"

LABEL="local.claude-ticket-watch"
PLIST="$HOME/Library/LaunchAgents/$LABEL.plist"
LOG="$HOME/Library/Logs/claude-ticket-watch.log"

stamp() { date '+%Y-%m-%d %H:%M:%S'; }
log() { echo "$(stamp) $*" >&2; }

interval_minutes() {
  local m
  m="$(cfg .watch.intervalMinutes)"
  case "$m" in ''|*[!0-9]*) m=5 ;; esac
  [ "$m" -ge 1 ] || m=1
  printf '%s\n' "$m"
}

is_handled() { grep -qx "$1" "$handled"; }
# Dry runs leave the bookkeeping alone, so trying it out never stops a real
# ticket from auto-starting later. (WF_DRY_RUN_RECORD=1 is for the tests.)
mark_handled() {
  if [ "${WF_DRY_RUN:-}" = "1" ] && [ "${WF_DRY_RUN_RECORD:-}" != "1" ]; then return 0; fi
  echo "$1" >> "$handled"
}

max_concurrent() { local m; m="$(cfg .watch.maxConcurrent)"; case "$m" in ''|*[!0-9]*) m=2 ;; esac; echo "$m"; }
max_run_minutes() { local m; m="$(cfg .watch.maxRunMinutes)"; case "$m" in ''|*[!0-9]*) m=120 ;; esac; echo "$m"; }
recording() { [ "${WF_DRY_RUN:-}" != "1" ] || [ "${WF_DRY_RUN_RECORD:-}" = "1" ]; }
ticket_status() { local f; f="$(ticket_state_file "$1")"; [ -s "$f" ] && jq -r '.status // ""' "$f" || echo ""; }

# active_sessions: live sessions still working on something (a session whose
# ticket already has its PR open or is done doesn't take a slot).
active_sessions() {
  local n
  for n in $(live_locks); do
    case "$n" in
      session-*) echo "$n" ;;
      *) case "$(ticket_status "$n")" in pr-open|waiting-pr-review|done) ;; *) echo "$n" ;; esac ;;
    esac
  done
}

# enforce_run_limit: stop sessions running (not waiting) for too long.
enforce_run_limit() {
  local n f since now limit pid
  limit=$(( $(max_run_minutes) * 60 ))
  now="$(date -u +%s)"
  for n in $(live_locks); do
    valid_key "$n" || continue
    f="$(ticket_state_file "$n")"
    [ -s "$f" ] || continue
    [ "$(jq -r '.status // ""' "$f")" = running ] || continue
    since="$(jq -r '.status_since // empty | fromdateiso8601' "$f" 2>/dev/null)" || continue
    [ -n "$since" ] && [ $((now - since)) -gt "$limit" ] || continue
    pid="$(cat "$(lock_dir "$n")/pid")"
    log "$n: running for over $(max_run_minutes) min; stopping session $pid"
    "$here/notify.sh" blocked "$n" "ran over $(max_run_minutes) min without reaching a checkpoint; session stopped"
    if recording; then
      set_ticket_status "$n" blocked || true
      kill -TERM "$pid" 2>/dev/null || true
    fi
  done
}

# cleanup_worktrees: remove a ticket's worktrees once its run is over, so the
# branch can be checked out normally in the developer's checkout. worktree.cleanup:
#   after-pr (default): the ticket has a PR (any state) and no live session
#   after-merge:        all its PRs are merged or closed
# worktree.sh refuses when anything is uncommitted or unpushed; then notify
# (once per distinct reason) and keep them. A later run re-creates them from
# the pushed branch.
cleanup_worktrees() {
  local root d key a main prs open any out wt policy
  policy="$(cfg .worktree.cleanup)"; [ -n "$policy" ] || policy="after-pr"
  root="$(worktree_root)"
  for d in "$root"/*; do
    [ -d "$d" ] || continue
    key="$(basename "$d")"
    valid_key "$key" || continue
    lock_alive "$key" && continue
    any=""; open=""
    for a in $(repo_aliases); do
      wt="$(ticket_worktree_path "$key" "$a")"
      [ ! -L "$wt" ] && [ -e "$wt/.git" ] || continue
      main="$(repo_path "$a")"
      # Can't tell (GitHub unreachable): leave it for the next pass.
      prs="$(cd "$main" && gh pr list --head "$(branch_name "$key")" --state all --json state 2>/dev/null)" || { any=""; break; }
      [ "$(jq 'length' <<<"$prs")" = 0 ] || any=1
      [ "$(jq '[.[] | select(.state == "OPEN")] | length' <<<"$prs")" = 0 ] || open=1
    done
    [ -n "$any" ] || continue
    [ "$policy" != "after-merge" ] || [ -z "$open" ] || continue
    if ! recording; then echo "would remove worktrees for $key"; continue; fi
    if out="$("$here/worktree.sh" remove "$key" 2>&1)"; then
      log "$key: run over ($policy); worktrees removed"
      [ -n "$open" ] || set_ticket_status "$key" "done" || true
    else
      log "$key: $(printf '%s' "$out" | tail -n 1)"
      "$here/notify.sh" blocked "$key" "$(printf '%s' "$out" | tail -n 1 | sed 's/^worktree.sh: //')"
    fi
  done
}

# preflight <KEY> <ticket-json>: everything that must hold before a session
# opens. Prints the problem and fails otherwise.
preflight() {
  local key="$1" out base a p n skip info labels k ctx=""
  gh auth status >/dev/null 2>&1 || { echo "gh is not authenticated (run: gh auth login)"; return 1; }
  if ! out="$("$here/mode.sh" "$key" 2>&1)"; then
    printf '%s\n' "$(printf '%s' "$out" | tail -n 1)"; return 1
  fi
  if ! out="$("$here/resolve-base.sh" "$key" 2>&1)"; then
    printf '%s\n' "$(printf '%s' "$out" | tail -n 1)"; return 1
  fi
  base="$(jq -r '.base' <<<"$out")"
  # Ticket gate: the opt-out label, and something to work from.
  skip="$(cfg .watch.skipLabel)"; [ -n "$skip" ] || skip="no-agent"
  if ! info="$("$here/jira.sh" get "$key" 2>&1)"; then
    printf '%s\n' "$(printf '%s' "$info" | tail -n 1)"; return 1
  fi
  labels="$(jq -r '.labels | join(" ")' <<<"$info")"
  case " $labels " in *" $skip "*) echo "$key: has the '$skip' label; not for the agent"; return 1 ;; esac
  # Context: a description, comments or attachments on the ticket, or a
  # description on one of its parents.
  [ "$(jq '(.description | length) + (.comments | length) + (.attachments | length)' <<<"$info")" -gt 0 ] && ctx=1
  if [ -z "$ctx" ]; then
    for k in $(jq -r '.chain[1:][].key' <<<"$out"); do
      [ "$("$here/jira.sh" get "$k" 2>/dev/null | jq '.description | length' 2>/dev/null || echo 0)" -gt 0 ] && { ctx=1; break; }
    done
  fi
  [ -n "$ctx" ] || { echo "$key: no description, comments or attachments, and no context from its parents"; return 1; }
  # The base branch exists where the work will most likely happen.
  for a in $(jq -r '.defaultRepos // [] | .[]' "$WF_CONFIG"); do
    p="$(repo_path "$a")"
    is_git_repo "$p" || continue
    if ! n="$(remote_branch_count "$p" "$base" 2>/dev/null)"; then
      echo "$key: could not check base $base on GitHub for $(basename "$p")"; return 1
    fi
    [ "$n" != 0 ] || { echo "$key: base $base not found in $(basename "$p")"; return 1; }
  done
  return 0
}

# order_pending <pending-json>: support tickets (investigate) start before
# feature tickets; within each group higher Jira priority first (lower rank),
# then the oldest update. Only tickets that could start now are classified
# (new, not handled, no live session, not blocked), so Jira isn't asked about
# the rest on every poll.
order_pending() {
  local p="$1" i n t k mode out="[]"
  n="$(jq 'length' <<<"$p")"
  i=0
  while [ "$i" -lt "$n" ]; do
    t="$(jq -c ".[$i]" <<<"$p")"; i=$((i + 1))
    k="$(jq -r '.key' <<<"$t")"
    mode="implement"
    if [ "$(jq -r '.state' <<<"$t")" = new ] && ! is_handled "$k" && ! lock_alive "$k" \
      && ! still_blocked "$k" "$(jq -r '.updated // ""' <<<"$t")"; then
      mode="$("$here/mode.sh" "$k" --detect-only 2>/dev/null | jq -r '.mode // "implement"')" || mode="implement"
    fi
    out="$(jq -c --argjson t "$t" --arg m "$mode" --argjson i "$i" '. + [$t + {mode: $m, order: $i}]' <<<"$out")"
  done
  jq -c 'sort_by((if .mode == "investigate" then 0 else 1 end), (.priority_rank // 99), .order)' <<<"$out"
}

# A block remembers the problem and the ticket's Jira "updated" time; the
# ticket is retried only once that changes (or the developer starts it themselves, which
# clears the block).
block_file() { echo "$state/watch-blocked-$1"; }
still_blocked() { # still_blocked <KEY> <updated>
  local f; f="$(block_file "$1")"
  [ -s "$f" ] || return 1
  [ "$(jq -r '.updated // ""' "$f" 2>/dev/null)" = "$2" ]
}
blocked() { # blocked <KEY> <problem> <updated>
  local key="$1" problem="$2"
  log "not starting $key: $problem"
  recording && jq -n --arg p "$problem" --arg u "$3" '{problem: $p, updated: $u}' > "$(block_file "$key")"
  "$here/notify.sh" blocked "$key" "$problem"
}

# resolve_terminal: the terminal app to open sessions in. watch.terminal is
# auto (default), Terminal, iTerm or none. auto, and iTerm when iTerm isn't
# installed, fall back to Terminal.
has_iterm() { open -Ra iTerm >/dev/null 2>&1; }
resolve_terminal() {
  local term; term="$(cfg .watch.terminal)"
  case "$term" in
    ""|auto|iTerm|iTerm2)
      if has_iterm; then echo iTerm; else echo Terminal; fi ;;
    *) echo "$term" ;;
  esac
}

launch() { # launch <KEY>
  local key="$1" term cmd
  term="$(resolve_terminal)"
  cmd="'$here/cli.sh' $key"
  if [ "${WF_DRY_RUN:-}" = "1" ]; then
    echo "would open $term: $cmd"
    return 0
  fi
  case "$term" in
    Terminal)
      osascript -e 'on run argv' -e 'tell application "Terminal" to do script (item 1 of argv)' -e 'end run' "$cmd" >/dev/null \
        || die "could not open a Terminal window (allow automation of Terminal in System Settings → Privacy & Security → Automation)"
      ;;
    iTerm|iTerm2)
      osascript -e 'on run argv' \
                -e 'tell application "iTerm"' \
                -e 'if (count of windows) = 0 then' \
                -e 'set w to (create window with default profile)' \
                -e 'else' \
                -e 'set w to current window' \
                -e 'tell w to create tab with default profile' \
                -e 'end if' \
                -e 'tell current session of w to write text (item 1 of argv)' \
                -e 'end tell' -e 'end run' "$cmd" >/dev/null \
        || die "could not open an iTerm window (allow automation of iTerm in System Settings → Privacy & Security → Automation)"
      ;;
    none)
      return 0
      ;;
    *)
      die "watch.terminal must be auto, Terminal, iTerm or none (got '$term')"
      ;;
  esac
}

# record_pr_outcomes: for PRs this workflow opened (pr_opened in the run log),
# log a pr_outcome event once each time their state changes: merged, closed or
# changes-requested. Never fails the check.
record_pr_outcomes() {
  local log t url last st info outcome nwo num count
  log="$state/runs.jsonl"
  [ -s "$log" ] || return 0
  while IFS=$'\t' read -r t url last; do
    [ -n "$url" ] || continue
    if ! info="$(gh pr view "$url" --json state,reviewDecision 2>/dev/null)"; then
      log "pr outcome: could not read $url"
      continue
    fi
    st="$(jq -r '.state' <<<"$info")"
    case "$st" in
      MERGED) outcome="merged" ;;
      CLOSED) outcome="closed" ;;
      *) [ "$(jq -r '.reviewDecision // ""' <<<"$info")" = "CHANGES_REQUESTED" ] && outcome="changes-requested" || outcome="" ;;
    esac
    [ -n "$outcome" ] && [ "$outcome" != "$last" ] || continue
    nwo="$(printf '%s' "$url" | sed -nE 's#https://github.com/([^/]+/[^/]+)/pull/[0-9]+.*#\1#p')"
    num="$(printf '%s' "$url" | sed -nE 's#.*/pull/([0-9]+).*#\1#p')"
    count="$(gh api "repos/$nwo/pulls/$num/comments" --jq 'length' 2>/dev/null || echo null)"
    if [ "${WF_DRY_RUN:-}" = "1" ] && [ "${WF_DRY_RUN_RECORD:-}" != "1" ]; then
      echo "would log pr_outcome $t $url $outcome"
    else
      "$here/log.sh" pr_outcome "$t" "$(jq -cn --arg u "$url" --arg o "$outcome" --argjson c "$count" '{url: $u, outcome: $o, review_comments: $c}')" \
        || log "pr outcome: could not log $url"
      log "$t: $url $outcome"
    fi
  done < <(jq -rs '
      ([.[] | select(.event == "pr_outcome")]) as $r
      | [.[] | select(.event == "pr_opened")] | unique_by(.url)[]
      | .url as $u
      | (($r | map(select(.url == $u)) | last | .outcome?) // "") as $last
      | select($last != "merged" and $last != "closed")
      | [.ticket, $u, $last] | @tsv' "$log" 2>/dev/null)
}

check_once() {
  local pending err n i t key summary st term problem updated running slots
  record_pr_outcomes
  cleanup_worktrees
  enforce_run_limit
  if [ -e "$WF_SKILL_DIR/PAUSE" ]; then
    log "paused (remove $WF_SKILL_DIR/PAUSE to resume); not starting anything"
    return 0
  fi
  if ! pending="$("$here/pending.sh" 2>"$state/watch-stderr")"; then
    err="$(tail -n 1 "$state/watch-stderr")"
    log "pending failed: $err"
    # Notify once per distinct error, not every poll.
    if [ "$(cat "$lastErr" 2>/dev/null)" != "$err" ]; then
      recording && printf '%s' "$err" > "$lastErr"
      "$here/notify.sh" blocked - "watcher can't check Jira: $err"
    fi
    return 1
  fi
  [ "${WF_DRY_RUN:-}" = "1" ] || rm -f "$lastErr"

  running="$(active_sessions | wc -l | tr -d ' ')"
  slots=$(( $(max_concurrent) - running ))
  if [ "$slots" -le 0 ]; then
    log "$running session(s) running (max $(max_concurrent)); not starting anything new"
    return 0
  fi

  term="$(cfg .watch.terminal)"
  pending="$(order_pending "$pending")"
  n="$(jq 'length' <<<"$pending")"
  i=0
  while [ "$i" -lt "$n" ] && [ "$slots" -gt 0 ]; do
    t="$(jq -c ".[$i]" <<<"$pending")"
    i=$((i + 1))
    key="$(jq -r '.key' <<<"$t")"
    is_handled "$key" && continue
    lock_alive "$key" && continue
    summary="$(jq -r '.summary' <<<"$t")"
    st="$(jq -r '.state' <<<"$t")"
    updated="$(jq -r '.updated // ""' <<<"$t")"
    if [ "$st" = "branch-exists" ]; then
      log "$key already has a branch; not auto-starting"
      "$here/notify.sh" info "$key" "already has a branch, not auto-started. Run: ticket $key"
      mark_handled "$key"
      continue
    fi
    still_blocked "$key" "$updated" && continue
    if ! problem="$(preflight "$key" "$t")"; then
      blocked "$key" "$problem" "$updated"
      continue
    fi
    rm -f "$(block_file "$key")"
    launch "$key"
    mark_handled "$key"
    slots=$((slots - 1))
    if [ "$term" = "none" ]; then
      log "$key is ready: $summary"
      "$here/notify.sh" info "$key" "ready: $summary. Run: ticket $key"
    else
      log "started $key: $summary"
      "$here/notify.sh" started "$key" "$summary"
    fi
  done
  log "check done ($running running before this pass)"
}

xml_escape() { printf '%s' "$1" | sed -e 's/&/\&amp;/g' -e 's/</\&lt;/g' -e 's/>/\&gt;/g'; }

cmd_install() {
  [ "$(uname -s)" = "Darwin" ] || die "install uses macOS launchd; elsewhere run 'ticket watch' or cron: */5 * * * * '$here/watch.sh' --once"
  mkdir -p "$(dirname "$PLIST")" "$(dirname "$LOG")"
  cat > "$PLIST" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>Label</key><string>$LABEL</string>
  <key>ProgramArguments</key>
  <array>
    <string>$(xml_escape "$here/watch.sh")</string>
  </array>
  <key>RunAtLoad</key><true/>
  <key>KeepAlive</key><true/>
  <key>ThrottleInterval</key><integer>60</integer>
  <key>ProcessType</key><string>Interactive</string>
  <key>EnvironmentVariables</key>
  <dict>
    <key>PATH</key><string>$(xml_escape "$PATH")</string>
    <key>HOME</key><string>$(xml_escape "$HOME")</string>
  </dict>
  <key>StandardOutPath</key><string>$(xml_escape "$LOG")</string>
  <key>StandardErrorPath</key><string>$(xml_escape "$LOG")</string>
</dict>
</plist>
EOF
  plutil -lint "$PLIST" >/dev/null || die "generated plist is invalid: $PLIST"
  launchctl bootout "gui/$(id -u)/$LABEL" 2>/dev/null || true
  launchctl bootstrap "gui/$(id -u)" "$PLIST" || die "launchctl bootstrap failed for $PLIST"
  # launchd's StartInterval timers can stay "pended" and never fire, so launchd
  # instead keeps the watch loop itself alive (it sleeps between checks) and
  # restarts it if it exits. Start it now rather than waiting on RunAtLoad.
  launchctl kickstart "gui/$(id -u)/$LABEL" || die "launchctl kickstart failed for $LABEL"
  echo "installed: checks every $(interval_minutes) min. Log: $LOG"
}

cmd_uninstall() {
  [ "$(uname -s)" = "Darwin" ] || die "install/uninstall use macOS launchd"
  launchctl bootout "gui/$(id -u)/$LABEL" 2>/dev/null || true
  rm -f "$PLIST"
  echo "uninstalled"
}

cmd_status() {
  if [ -f "$PLIST" ] && launchctl print "gui/$(id -u)/$LABEL" >/dev/null 2>&1; then
    if launchctl print "gui/$(id -u)/$LABEL" | grep -q '^	state = running'; then
      echo "background watch: running (checks every $(interval_minutes) min)"
    else
      echo "background watch: installed but NOT running (see the log below)"
    fi
  else
    echo "background watch: not installed"
  fi
  echo "live sessions: $(live_locks | tr '\n' ' ')"
  [ ! -e "$WF_SKILL_DIR/PAUSE" ] || echo "PAUSED: remove $WF_SKILL_DIR/PAUSE to resume"
  echo "handled tickets: $(tr '\n' ' ' < "$handled")"
  [ ! -f "$LOG" ] || { echo "--- last log lines ($LOG)"; tail -n 10 "$LOG"; }
}

case "${1:-}" in
  --once) check_once || exit 1 ;;
  install) cmd_install ;;
  uninstall) cmd_uninstall ;;
  status) cmd_status ;;
  "")
    m="$(interval_minutes)"
    log "watching for In Progress tickets every $m min (Ctrl-C to stop)"
    while :; do
      check_once || true
      sleep $((m * 60))
    done
    ;;
  *) die "usage: watch.sh [--once | install | uninstall | status]" ;;
esac

#!/usr/bin/env bash
# cleanup.sh <KEY> <outcome>   end a /ticket run (SKILL.md step 12). outcome is
#                              pr-opened, report-posted, blocked or abandoned.
#   1. stops the ticket's recorded background processes (proc.sh stop)
#   2. deletes its temp folder (worktree.sh tmp)
#   3. pr-opened / report-posted only, unless worktree.cleanup is after-merge:
#      removes its worktrees and PR review files (worktree.sh remove), which
#      refuses if anything is uncommitted or unpushed
#   4. logs finished with the outcome
#   Exit 1 when the worktrees were kept; the reason is printed.
#
# cleanup.sh session-end       SessionEnd hook (added by cli.sh; hook JSON on
#   stdin): does 1 and 2 for the ticket this session worked on, so closing a
#   session never leaves a dev server running. Worktrees are left to the run
#   (or the watcher). Skipped on /clear. Never fails.
set -euo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
. "$here/lib.sh"

stop_and_clear() { # stop_and_clear <KEY>
  "$here/proc.sh" stop "$1" || info "$1: could not stop every process"
  rm -rf "$(ticket_tmp_dir "$1")"
}

session_end() {
  local input key
  input="$(cat 2>/dev/null || true)"
  [ "$(jq -r '.reason // ""' <<<"$input" 2>/dev/null)" != clear ] || return 0
  key="$(session_ticket 2>/dev/null)" || return 0
  valid_key "$key" || return 0
  stop_and_clear "$key" >/dev/null 2>&1 || true
}

cmd_cleanup() {
  local key="$1" outcome="$2" kept=0 mode
  require_key "$key"
  case "$outcome" in pr-opened|report-posted|blocked|abandoned) ;;
    *) die "outcome must be pr-opened, report-posted, blocked or abandoned" ;; esac
  stop_and_clear "$key"
  echo "$key: temp files deleted"
  mode="$(cfg .worktree.cleanup)"
  case "$outcome" in
    pr-opened|report-posted)
      if [ "$mode" = after-merge ]; then
        echo "$key: worktrees kept until the PR merges (worktree.cleanup: after-merge)"
      elif ! "$here/worktree.sh" remove "$key"; then
        kept=1
      fi ;;
    *) echo "$key: worktrees kept (run $outcome; they hold the unfinished work)" ;;
  esac
  "$here/log.sh" finished "$key" "$(jq -cn --arg o "$outcome" '{outcome: $o}')"
  return "$kept"
}

case "${1:-}" in
  session-end) session_end; exit 0 ;;
  *) [ $# -eq 2 ] || die "usage: cleanup.sh <KEY> pr-opened|report-posted|blocked|abandoned | cleanup.sh session-end"
     cmd_cleanup "$1" "$2" ;;
esac

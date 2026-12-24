#!/usr/bin/env bash
# cli.sh: the `ticket` terminal command (installed as ~/.local/bin/ticket).
#
#   ticket [KEY] [--investigate|--implement] [--base B] [--repos be,fe] [--model M] [--effort E]
#                                                   start a /ticket session
#   ticket resume [KEY]                             go back to a /ticket session
#   ticket rule "<feedback>" | --from-log           start a /rule session
#   ticket pending                                  list tickets ready for pickup
#   ticket doctor                                   health check
#   ticket watch [--once | install | uninstall | status]  auto-start In Progress tickets
#   ticket review KEY                               review a ticket before approving
#
# Sessions are interactive Claude Code sessions: talk to the agent directly.
# They start in the worktree root; each ticket works in its own worktrees.
set -euo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
. "$here/lib.sh"

usage() {
  sed -n '4,14p' "$0" | sed 's/^# \{0,1\}//'
}

# Repo paths for a session, one per line. The first is the working directory:
# always the first existing defaultRepos entry, so `ticket resume` (which looks
# sessions up by directory) finds every session. The rest become
# permissions.additionalDirectories.
# Sessions run in the worktree root: every ticket's worktrees live under it
# (<root>/<KEY>/<repo>), and `ticket resume` (which looks sessions up by
# directory) finds them all. The main checkouts are added read-only in spirit:
# the agent reads AGENTS.md etc. there but works only in worktrees.
start_claude() { # start_claude <session-name> [claude args...]
  local name="$1" root args=() a p
  shift
  args=("$@")
  need_cmd claude
  root="$(worktree_root)"
  mkdir -p "$root"
  # Extra directories go in permissions.additionalDirectories, not --add-dir:
  # --add-dir asks "Is this a directory you trust?" for each one in every new
  # session, which stalls auto-started tickets. Same file access, no prompt.
  local dirs=()
  for a in $(repo_aliases); do
    p="$(repo_path "$a")"
    is_git_repo "$p" && dirs+=("$p")
  done
  # The skill dir, so /rule can edit AGENT_RULES.md and config.json.
  dirs+=("$WF_SKILL_DIR")
  # Model and effort: --model/--effort on this run (SESSION_MODEL/SESSION_EFFORT),
  # else session.model / session.effort from config, else Claude Code's default.
  local model effort
  model="${SESSION_MODEL:-$(cfg .session.model)}"
  effort="${SESSION_EFFORT:-$(cfg .session.effort)}"
  [ -z "$model" ] || args+=(--model "$model")
  [ -z "$effort" ] || args+=(--effort "$effort")
  # No "Co-Authored-By: Claude" in commits, no "Generated with Claude Code" in PRs.
  # SessionEnd: closing the session stops the ticket's background processes.
  args+=(--settings "$(jq -cn --arg end "'$here/cleanup.sh' session-end" '{
      attribution: {commit: "", pr: ""},
      permissions: {additionalDirectories: $ARGS.positional},
      hooks: {SessionEnd: [{hooks: [{type: "command", command: $end}]}]}
    }' --args "${dirs[@]}")")
  # One session per ticket: an atomic lock holding this PID (exec keeps it).
  # Sessions without a key yet still take a lock, so the watcher counts them.
  case "$name" in
    ticket*)
      if ! take_lock "${LOCK_KEY:-session-$$}" "$$"; then
        die "${LOCK_KEY} already has a running session (pid $(cat "$(lock_dir "$LOCK_KEY")/pid")); switch to that window"
      fi
      # The developer starting a ticket themselves clears a watcher block.
      [ -z "${LOCK_KEY:-}" ] || rm -f "$(wf_state_dir)/watch-blocked-$LOCK_KEY"
      ;;
  esac
  cd "$root"
  exec claude -n "$name" "${args[@]}"
}

# review_ticket <KEY>: everything needed to review a ticket before approving,
# in its own VS Code window (one per ticket, so parallel reviews don't mix):
# a workspace with only that ticket's worktrees (not your checkouts) and a
# diff per repo against the point it branched off its base (uncommitted
# changes included). Also prints commits and changed files per repo.
review_ticket() {
  local key="$1" wts base dir ws n i wt repo mb code files=()
  require_key "$key"
  wts="$("$here/worktree.sh" list | jq -c --arg k "$key" '[.[] | select(.ticket == $k)]')"
  n="$(jq 'length' <<<"$wts")"
  [ "$n" -gt 0 ] || die "$key has no worktrees (removed after its PR?). Check the branch out instead: git checkout $(branch_name "$key")"
  base="$(ticket_base "$key")"
  dir="$(wf_state_dir)/review/$key"
  mkdir -p "$dir"
  ws="$dir/$key.code-workspace"
  i=0
  while [ "$i" -lt "$n" ]; do
    wt="$(jq -r ".[$i].path" <<<"$wts")"
    repo="$(basename "$wt")"
    i=$((i + 1))
    git -C "$wt" fetch --quiet origin "$base" 2>/dev/null || true
    mb="$(git -C "$wt" merge-base "origin/$base" HEAD)" || die "$repo: can't find where $key branched off origin/$base"
    echo "== $repo ($key, base $base)"
    echo "-- commits"
    git -C "$wt" log --oneline "$mb..HEAD" | sed 's/^/   /'
    echo "-- files (vs base, uncommitted included)"
    git -C "$wt" diff --stat "$mb" | sed 's/^/   /'
    if [ -n "$(git -C "$wt" ls-files --others --exclude-standard)" ]; then
      echo "   ! untracked files, not in the diff:"; git -C "$wt" ls-files --others --exclude-standard | sed 's/^/     /'
    fi
    git -C "$wt" diff "$mb" > "$dir/$repo.diff"
    files+=("$dir/$repo.diff")
  done
  jq -n --arg k "$key" --argjson w "$wts" '{
      folders: [$w[] | {name: "\($k) \u00b7 \(.path | split("/") | last)", path: .path}],
      settings: {"window.title": "\($k) review \u2014 ${activeEditorShort}"}
    }' > "$ws"
  echo "-- diffs: ${files[*]}"
  code="${WF_CODE:-$(command -v code || true)}"
  [ -n "$code" ] || [ ! -x "/Applications/Visual Studio Code.app/Contents/Resources/app/bin/code" ] \
    || code="/Applications/Visual Studio Code.app/Contents/Resources/app/bin/code"
  if [ -n "$code" ]; then
    "$code" -n "$ws" "${files[@]}" >/dev/null 2>&1 || die "could not open VS Code; open $ws yourself"
    echo "opened a new VS Code window: $key review"
  else
    echo "VS Code not found; open $ws"
  fi
}

cmd="${1:-}"
case "$cmd" in
  -h|--help|help)
    usage
    ;;
  doctor)
    exec "$here/doctor.sh"
    ;;
  pending)
    exec "$here/pending.sh"
    ;;
  watch)
    shift
    exec "$here/watch.sh" "$@"
    ;;
  review)
    shift
    [ $# -eq 1 ] || die "usage: ticket review <KEY>"
    review_ticket "$1"
    ;;
  rule)
    shift
    start_claude "rule" "/rule $*"
    ;;
  resume)
    shift
    if [ -n "${1:-}" ]; then
      require_key "$1"
      LOCK_KEY="$1" start_claude "ticket $1" --resume "ticket $1"
    else
      start_claude "ticket" --resume
    fi
    ;;
  *)
    # Everything else is passed to /ticket as-is; only the key is read here,
    # to name the session.
    # --model/--effort are for the session itself, not for /ticket.
    key=""
    prev=""
    pass=()
    SESSION_MODEL=""
    SESSION_EFFORT=""
    for arg in "$@"; do
      case "$prev" in
        --model) SESSION_MODEL="$arg"; prev=""; continue ;;
        --effort) SESSION_EFFORT="$arg"; prev=""; continue ;;
      esac
      case "$arg" in
        --model|--effort) prev="$arg"; continue ;;
        --base|--repos|--investigate|--implement) ;;
        -*) die "unknown option: $arg (see: ticket help)" ;;
        *) if [ "$prev" != "--base" ] && [ "$prev" != "--repos" ] && valid_key "$arg"; then key="$arg"; fi ;;
      esac
      pass+=("$arg")
      prev="$arg"
    done
    case "$prev" in --model|--effort) die "$prev needs a value" ;; esac
    LOCK_KEY="$key" start_claude "ticket${key:+ $key}" "/ticket ${pass[*]:-}"
    ;;
esac

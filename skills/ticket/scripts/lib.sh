# shellcheck shell=bash
# Shared helpers for the /ticket scripts. Sourced, never executed.
# bash 3.2 compatible: no associative arrays, no mapfile, no ${var,,}.

if [ "${BASH_SOURCE[0]}" = "$0" ]; then
  echo "lib.sh is meant to be sourced, not executed" >&2
  exit 1
fi

WF_SCRIPTS_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
WF_SKILL_DIR="${WF_SKILL_DIR:-$(dirname "$WF_SCRIPTS_DIR")}"
WF_CONFIG="${WF_CONFIG:-$WF_SKILL_DIR/config.json}"
WF_ENV_FILE="${WF_ENV_FILE:-$WF_SKILL_DIR/.env}"
WF_PROG="$(basename "$0")"

# die <message>: one-line reason on stderr, non-zero exit.
die() {
  echo "$WF_PROG: $*" >&2
  exit 1
}

# info <message>: progress/status on stderr (stdout is reserved for data).
info() {
  echo "$*" >&2
}

need_cmd() {
  local c
  for c in "$@"; do
    command -v "$c" >/dev/null 2>&1 || die "required command not found: $c"
  done
}

need_cmd jq

[ -f "$WF_CONFIG" ] || die "config not found: $WF_CONFIG"
jq -e . "$WF_CONFIG" >/dev/null 2>&1 || die "config is not valid JSON: $WF_CONFIG"

# cfg <jq-path>: value from config.json. Unset/null -> empty string.
# Strings print raw, booleans/numbers as text, arrays/objects as compact JSON.
cfg() {
  jq -r "($1) as \$v
    | if \$v == null then \"\"
      elif (\$v | type) == \"string\" then \$v
      elif (\$v | type) == \"boolean\" or (\$v | type) == \"number\" then (\$v | tostring)
      else (\$v | tojson) end" "$WF_CONFIG"
}

# load_env: read KEY=VALUE lines from .env. Variables already set in the
# environment win, so a single run can override a value.
load_env() {
  [ -f "$WF_ENV_FILE" ] || return 0
  local line key val
  while IFS= read -r line || [ -n "$line" ]; do
    line="${line#"${line%%[![:space:]]*}"}"
    case "$line" in ''|'#'*) continue ;; esac
    line="${line#export }"
    case "$line" in *=*) ;; *) continue ;; esac
    key="${line%%=*}"
    val="${line#*=}"
    case "$key" in *[!A-Za-z0-9_]*|'') continue ;; esac
    case "$val" in
      \"*\") val="${val#\"}"; val="${val%\"}" ;;
      \'*\') val="${val#\'}"; val="${val%\'}" ;;
    esac
    if [ -z "$(eval "printf '%s' \"\${$key:-}\"")" ]; then
      export "$key=$val"
    fi
  done < "$WF_ENV_FILE"
}

# require_env VAR...: fail if any is empty.
require_env() {
  local v
  for v in "$@"; do
    [ -n "$(eval "printf '%s' \"\${$v:-}\"")" ] || die "$v is not set (add it to $WF_ENV_FILE)"
  done
}

# default_base: the base when a ticket has no Epic above it. A leftover
# baseBranch from an old config is ignored on purpose.
default_base() {
  local b
  b="$(cfg .defaultBase)" || exit 1
  [ -n "$b" ] || b="main"
  printf '%s\n' "$b"
}

# Per-ticket state (the resolved base), outside the repos.
ticket_state_file() {
  printf '%s/tickets/%s.json\n' "$(wf_state_dir)" "$1"
}

# worktree_root: where per-ticket worktrees live (config worktreeRoot).
worktree_root() {
  local r
  r="$(cfg .worktreeRoot)" || exit 1
  [ -n "$r" ] || r="$HOME/.manara-worktrees"
  expand_path "$r"
}

# ticket_worktree_path <KEY> <alias>: the ticket's worktree for a repo, at
# <worktreeRoot>/<KEY>/<repo-folder> (named after the repo folder so sibling
# links like ../manara-backend still work). All new work happens here, never in
# the main checkout (repos.<alias>.path).
ticket_worktree_path() {
  local main root
  main="$(repo_path "$2")" || exit 1
  root="$(worktree_root)" || exit 1
  printf '%s/%s/%s\n' "$root" "$1" "$(basename "$main")"
}

# ticket_tmp_dir <KEY>: the ticket's scratch folder (PR body, logs of
# background processes). cleanup.sh deletes it at the end of the run.
ticket_tmp_dir() {
  printf '%s/_tmp/%s\n' "$(worktree_root)" "$1"
}

# ticket_repo_path <KEY> <alias>: where commit/pr/ci act for a ticket: its
# worktree, or, for a run that started before worktrees existed (no worktree,
# main checkout on the ticket branch), that checkout until the run finishes.
ticket_repo_path() {
  local main wt br
  wt="$(ticket_worktree_path "$1" "$2")" || exit 1
  main="$(repo_path "$2")" || exit 1
  if [ ! -e "$wt" ] && is_git_repo "$main"; then
    br="$(branch_name "$1")" || exit 1
    if [ "$(git -C "$main" symbolic-ref --quiet --short HEAD 2>/dev/null)" = "$br" ]; then
      printf '%s\n' "$main"
      return 0
    fi
  fi
  printf '%s\n' "$wt"
}

# set_ticket_status <KEY> <status> [json-fields]: merge into the ticket state.
# Status: running, waiting-plan, waiting-review, pr-open, waiting-pr-review,
# blocked, done.
set_ticket_status() {
  local f now extra="${3:-}"
  [ -n "$extra" ] || extra='{}'
  f="$(ticket_state_file "$1")" || return 1
  mkdir -p "$(dirname "$f")"
  now="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
  [ -s "$f" ] || echo '{}' > "$f"
  jq --arg s "$2" --arg now "$now" --argjson extra "$extra" \
    '. + $extra + {status: $s, status_since: $now} | .started_at = (.started_at // $now)' "$f" > "$f.tmp" \
    && mv "$f.tmp" "$f"
}

# Session locks: one directory per ticket session (mkdir is atomic), holding
# the session's pid and start time. A lock whose pid is gone is stale.
lock_dir() { printf '%s/locks/%s\n' "$(wf_state_dir)" "$1"; }

lock_alive() { # lock_alive <name>: the lock exists and its process runs
  local d pid
  d="$(lock_dir "$1")"
  [ -f "$d/pid" ] || return 1
  pid="$(cat "$d/pid")"
  kill -0 "$pid" 2>/dev/null
}

# take_lock <name> <pid>: fails if a live session already holds it.
take_lock() {
  local d
  d="$(lock_dir "$1")"
  mkdir -p "$(dirname "$d")"
  if ! mkdir "$d" 2>/dev/null; then
    if lock_alive "$1"; then return 1; fi
    rm -rf "$d"                      # stale: its session is gone
    mkdir "$d" 2>/dev/null || return 1
  fi
  echo "$2" > "$d/pid"
  date +%s > "$d/started"
}

# ancestor_session_lock: the name of the session lock held by this process or
# one of its ancestors. A ticket session's lock holds the claude process's pid
# (cli.sh execs claude), and scripts and hooks run as its descendants.
ancestor_session_lock() {
  local pid=$$ i=0 d dir
  dir="$(wf_state_dir)/locks"
  [ -d "$dir" ] || return 1
  while [ -n "$pid" ] && [ "$pid" -gt 1 ] && [ "$i" -lt 25 ]; do
    for d in "$dir"/*; do
      [ -f "$d/pid" ] && [ "$(cat "$d/pid")" = "$pid" ] && { basename "$d"; return 0; }
    done
    pid="$(ps -o ppid= -p "$pid" 2>/dev/null | tr -d ' ')"
    i=$((i + 1))
  done
  return 1
}

# session_ticket: the ticket this session works on: its lock's name, or, for a
# session started without a key, the key log.sh recorded when the run started.
session_ticket() {
  local n
  n="$(ancestor_session_lock)" || return 1
  if valid_key "$n"; then printf '%s\n' "$n"; return 0; fi
  [ -s "$(lock_dir "$n")/key" ] || return 1
  cat "$(lock_dir "$n")/key"
}

# remember_session_ticket <KEY>: record the key in a keyless session's lock.
remember_session_ticket() {
  local n
  n="$(ancestor_session_lock)" || return 0
  valid_key "$n" || printf '%s\n' "$1" > "$(lock_dir "$n")/key"
}

# live_locks: names of locks whose session is still running.
live_locks() {
  local d n
  for d in "$(wf_state_dir)/locks"/*; do
    [ -d "$d" ] || continue
    n="$(basename "$d")"
    if lock_alive "$n"; then echo "$n"; else rm -rf "$d"; fi
  done
}

# ticket_base <KEY>: the base this ticket's branch and PR use. Resolved once
# per run by resolve-base.sh and stored, so branch.sh and pr.sh always agree
# even if the ticket is re-parented mid-run. WF_BASE (from --base) re-resolves
# so the override replaces the stored value.
ticket_base() {
  local key="$1" f b
  f="$(ticket_state_file "$key")" || exit 1
  if [ -n "${WF_BASE:-}" ] || [ ! -s "$f" ]; then
    "$WF_SCRIPTS_DIR/resolve-base.sh" "$key" >/dev/null || exit 1
  fi
  b="$(jq -r '.base // empty' "$f")" || exit 1
  [ -n "$b" ] || die "no base stored for $key in $f"
  printf '%s\n' "$b"
}

# repo_aliases: configured aliases, space separated.
repo_aliases() {
  jq -r '.repos // {} | keys_unsorted | join(" ")' "$WF_CONFIG"
}

expand_path() {
  local p="$1"
  # shellcheck disable=SC2088 # matching a literal ~ on purpose
  case "$p" in
    "~") p="$HOME" ;;
    "~/"*) p="$HOME/${p#\~/}" ;;
  esac
  printf '%s\n' "$p"
}

# repo_path <alias>: expanded path, or fail listing known aliases.
repo_path() {
  local a="$1" p
  p="$(jq -r --arg a "$a" '.repos[$a].path // ""' "$WF_CONFIG")" || exit 1
  [ -n "$p" ] || die "unknown repo alias '$a' (known: $(repo_aliases))"
  expand_path "$p"
}

# render <template> [name value]...: literal placeholder substitution.
# Done in jq with split/join in a single pass, so values containing &, quotes,
# slashes, braces or other placeholders are inserted verbatim.
# Unknown placeholders are left untouched.
render() {
  local tpl="$1"
  shift
  [ $(( $# % 2 )) -eq 0 ] || die "render: placeholder arguments must be name/value pairs"
  jq -nrj --arg t "$tpl" '
    ($ARGS.positional) as $p
    | (reduce range(0; $p | length; 2) as $i ({}; .[$p[$i]] = $p[$i + 1])) as $m
    | ($t | split("{")) as $parts
    | $parts[0] + ($parts[1:] | map(
        . as $s
        | ($s | index("}")) as $j
        | if $j != null and ($m | has($s[:$j])) then $m[$s[:$j]] + $s[$j + 1:]
          else "{" + $s end
      ) | join(""))
  ' --args "$@"
}

# wf_author: the developer's name for the {author} placeholder in commit and
# PR title patterns (e.g. "Jaz" in "Jaz/[MTP-1]: ..."). `author` in config,
# else the first word of `git config user.name`.
wf_author() {
  local a
  a="$(cfg .author)"
  [ -n "$a" ] || a="$(git config --global user.name 2>/dev/null | awk '{print $1}')"
  [ -n "$a" ] || die "set \"author\" in $WF_CONFIG (your name for commit and PR titles)"
  printf '%s\n' "$a"
}

# author_for <template...>: wf_author if any template uses {author}, else
# empty, so configs without {author} never need it set.
author_for() {
  local t
  for t in "$@"; do
    case "$t" in *"{author}"*) wf_author; return ;; esac
  done
}

valid_key() {
  printf '%s' "$1" | grep -Eq '^[A-Z][A-Z0-9_]*-[0-9]+$'
}

require_key() {
  [ -n "${1:-}" ] || die "missing ticket key"
  valid_key "$1" || die "not a ticket key: '$1' (expected e.g. MTP-12345)"
}

# branch_name <KEY>
branch_name() {
  local pat
  pat="$(cfg .branchPattern)" || exit 1
  [ -n "$pat" ] || pat="{ticketKey}"
  render "$pat" ticketKey "$1"
}

jira_site() {
  local s
  s="$(cfg .jira.site)"
  [ -n "$s" ] || die "jira.site is not set in config"
  case "$s" in *YOUR-SITE*) die "jira.site is still the placeholder in $WF_CONFIG" ;; esac
  printf '%s\n' "${s%/}"
}

# ticket_url <KEY>
ticket_url() {
  local site
  site="$(jira_site)" || exit 1
  printf '%s/browse/%s\n' "$site" "$1"
}

urlencode() {
  jq -rn --arg s "$1" '$s | @uri'
}

# jira_api <METHOD> <path> [json-body]: prints the response body.
# Fails with Jira's error messages on non-2xx.
jira_api() {
  local method="$1" path="$2" body="${3:-}" site auth out code resp
  need_cmd curl
  load_env
  require_env JIRA_EMAIL JIRA_API_TOKEN
  site="$(jira_site)" || exit 1
  auth="$(printf '%s:%s' "$JIRA_EMAIL" "$JIRA_API_TOKEN" | base64 | tr -d '\n')"
  # Credentials go through a curl config on a pipe, not the process args.
  if [ -n "$body" ]; then
    out="$(printf 'header = "Authorization: Basic %s"\n' "$auth" \
      | curl -sS -K - -X "$method" -H 'Accept: application/json' -H 'Content-Type: application/json' \
          --data-binary "$body" -w '\n%{http_code}' "$site$path")" || die "request to Jira failed: $method $path"
  else
    out="$(printf 'header = "Authorization: Basic %s"\n' "$auth" \
      | curl -sS -K - -X "$method" -H 'Accept: application/json' \
          -w '\n%{http_code}' "$site$path")" || die "request to Jira failed: $method $path"
  fi
  code="${out##*$'\n'}"
  resp="${out%$'\n'*}"
  [ "$code" = "$out" ] && resp=""
  case "$code" in
    2??) printf '%s' "$resp" ;;
    *)
      local msg
      msg="$(printf '%s' "$resp" | jq -r '[(.errorMessages // [])[], ((.errors // {}) | to_entries[] | "\(.key): \(.value)")] | join("; ")' 2>/dev/null || true)"
      [ -n "$msg" ] || msg="$(printf '%s' "$resp" | head -c 200 | tr '\n' ' ')"
      die "Jira $method $path returned HTTP $code${msg:+: $msg}"
      ;;
  esac
}

# jira_download <path> <outfile>: download a binary (e.g. an attachment).
# Jira redirects attachment content to its media host; curl does not forward
# the Authorization header across hosts, and the redirect URL carries its own token.
jira_download() {
  local path="$1" out="$2" site auth code
  need_cmd curl
  load_env
  require_env JIRA_EMAIL JIRA_API_TOKEN
  site="$(jira_site)" || exit 1
  auth="$(printf '%s:%s' "$JIRA_EMAIL" "$JIRA_API_TOKEN" | base64 | tr -d '\n')"
  code="$(printf 'header = "Authorization: Basic %s"\n' "$auth" \
    | curl -sS -L -K - -o "$out.part" -w '%{http_code}' "$site$path")" || { rm -f "$out.part"; die "download from Jira failed: $path"; }
  if [ "$code" != 200 ]; then
    rm -f "$out.part"
    die "Jira GET $path returned HTTP $code"
  fi
  mv "$out.part" "$out"
}

# slack_api <method> [json-body]: prints the response; fails when ok is false.
slack_api() {
  local method="$1" body="${2:-}" resp err
  need_cmd curl
  load_env
  require_env SLACK_USER_TOKEN
  if [ -n "$body" ]; then
    resp="$(printf 'header = "Authorization: Bearer %s"\n' "$SLACK_USER_TOKEN" \
      | curl -sS -K - -X POST -H 'Content-Type: application/json; charset=utf-8' \
          --data-binary "$body" "https://slack.com/api/$method")" || die "request to Slack failed: $method"
  else
    resp="$(printf 'header = "Authorization: Bearer %s"\n' "$SLACK_USER_TOKEN" \
      | curl -sS -K - -X POST "https://slack.com/api/$method")" || die "request to Slack failed: $method"
  fi
  # Slack answers HTTP 200 even on failure; the ok field is the truth.
  if [ "$(printf '%s' "$resp" | jq -r '.ok // false' 2>/dev/null)" != "true" ]; then
    err="$(printf '%s' "$resp" | jq -r '.error // empty' 2>/dev/null || true)"
    die "Slack $method failed: ${err:-unexpected response: $(printf '%s' "$resp" | head -c 200)}"
  fi
  printf '%s' "$resp"
}

# State that must outlive a run (attachment cache, watcher bookkeeping, the
# active-session lock). Outside the repos, never committed.
wf_state_dir() {
  printf '%s\n' "${WF_STATE_DIR:-${XDG_CACHE_HOME:-$HOME/.cache}/claude-ticket}"
}

# remote_branch_count <repo-path> <branch>: prints 1 if the branch exists on
# GitHub, 0 if not. Uses gh over HTTPS (more reliable here than git over SSH).
# Fails (non-zero) when GitHub can't be asked, so callers never mistake an
# outage for "branch missing".
remote_branch_count() {
  (cd "$1" && gh api "repos/{owner}/{repo}/git/matching-refs/heads/$2" \
    --jq "map(select(.ref == \"refs/heads/$2\")) | length")
}

# mask_emails: stdin -> stdout with email addresses replaced by <email>.
# Support tickets carry customer data; it must never reach PR titles,
# commits, Slack, notifications or the run log.
mask_emails() {
  sed -E 's/[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\.[A-Za-z]{2,}/<email>/g'
}

# desktop_notify <title> <body>: best-effort desktop notification; never fails.
# WF_DRY_RUN=1 prints instead. Respects notify.enabled / notify.sound.
desktop_notify() {
  local title="$1" body="$2" sound
  [ "$(cfg .notify.enabled)" != "false" ] || return 0
  sound="$(cfg .notify.sound)"
  [ -n "$sound" ] || sound="Glass"
  body="$(printf '%s' "$body" | tr '\n' ' ' | cut -c1-200)"
  if [ "${WF_DRY_RUN:-}" = "1" ]; then
    printf 'title: %s\nbody: %s\n' "$title" "$body"
    return 0
  fi
  # terminal-notifier (if installed) makes notifications clickable, but it
  # can fail outside a GUI session (e.g. under launchd); fall back to osascript.
  if command -v terminal-notifier >/dev/null 2>&1; then
    if [ -n "${__CFBundleIdentifier:-}" ]; then
      terminal-notifier -title "$title" -message "$body" -sound "$sound" -group claude-ticket \
        -activate "$__CFBundleIdentifier" >/dev/null 2>&1 && return 0
    else
      terminal-notifier -title "$title" -message "$body" -sound "$sound" -group claude-ticket \
        >/dev/null 2>&1 && return 0
    fi
  fi
  if [ "$(uname -s)" = "Darwin" ]; then
    osascript -e 'on run argv' \
              -e 'display notification (item 2 of argv) with title (item 1 of argv) sound name (item 3 of argv)' \
              -e 'end run' "$title" "$body" "$sound" >/dev/null 2>&1 \
      || info "notify: could not show a notification"
  elif command -v notify-send >/dev/null 2>&1; then
    notify-send "$title" "$body" || info "notify: notify-send failed"
  else
    printf '\a' > /dev/tty 2>/dev/null || true
  fi
  return 0
}

# git_clean <path>: succeeds when there are no staged, unstaged or untracked changes.
git_clean() {
  [ -z "$(git -C "$1" status --porcelain 2>/dev/null)" ]
}

is_git_repo() {
  [ -d "$1" ] && [ "$(git -C "$1" rev-parse --is-inside-work-tree 2>/dev/null)" = "true" ]
}

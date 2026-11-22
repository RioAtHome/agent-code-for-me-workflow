#!/usr/bin/env bash
# doctor.sh: read-only health check. One ok/FAIL line per item; exits
# non-zero if anything failed.
set -uo pipefail
. "$(cd "$(dirname "$0")" && pwd)/lib.sh"

failed=0
ok() { echo "ok    $*"; }
bad() { echo "FAIL  $*"; failed=1; }

# Run a check in a subshell so a die inside lib helpers becomes a FAIL line.
check() { # check <label> <command...>; command prints detail on stdout
  local label="$1" out
  shift
  if out="$( (set -e; "$@") 2>&1)"; then
    ok "$label${out:+: $out}"
  else
    bad "$label: $(printf '%s' "$out" | tail -n 1 | sed "s/^[a-z]*\.sh: //")"
  fi
}

for c in git gh jq curl; do
  if command -v "$c" >/dev/null 2>&1; then ok "$c installed"; else bad "$c not installed"; fi
done

if command -v gh >/dev/null 2>&1; then
  check "gh authenticated" sh -c 'gh auth status >/dev/null 2>&1 || { echo "run: gh auth login"; exit 1; }'
fi

load_env
if [ -f "$WF_ENV_FILE" ]; then
  case "$(uname -s)" in
    Darwin|*BSD) mode="$(stat -f '%Lp' "$WF_ENV_FILE" 2>/dev/null || echo '?')" ;;
    *) mode="$(stat -c '%a' "$WF_ENV_FILE" 2>/dev/null || echo '?')" ;;
  esac
  if [ "$mode" = 600 ]; then ok ".env permissions 600"; else bad ".env permissions are $mode, expected 600 (chmod 600 $WF_ENV_FILE)"; fi
else
  bad ".env missing: $WF_ENV_FILE"
fi

jira_me() { jira_api GET /rest/api/3/myself | jq -r '"\(.displayName) <\(.emailAddress // "hidden")>"'; }
check "Jira credentials" jira_me

# Slack is optional: no token means PRs are not announced.
if [ -z "${SLACK_USER_TOKEN:-}" ]; then
  echo "skip  Slack: SLACK_USER_TOKEN not set, PRs won't be posted"
else
  slack_me() { slack_api auth.test | jq -r '"\(.user) on \(.team)"'; }
  check "Slack token" slack_me
  channel="$(cfg .slack.channel)"
  case "$channel" in ''|C0XXXXXXX) bad "slack.channel is not set" ;; *) ok "slack.channel $channel" ;; esac
fi

# {author} in commit / PR title patterns needs a name.
pats="$(cfg .commitPattern)$(cfg .prTitlePattern)"
case "$pats" in
  *"{author}"*) check "author for commit and PR titles" wf_author ;;
esac

# Each ticket's base comes from its Epic; doctor checks the fallback.
base="$(default_base 2>/dev/null || true)"
[ -n "$base" ] && ok "default base: $base (tickets with no Epic)" || bad "defaultBase could not be read"

for a in $(repo_aliases); do
  p="$(repo_path "$a")"
  if ! is_git_repo "$p"; then
    bad "repo $a: not a git repository: $p"
    continue
  fi
  # ls-remote reads the remote without touching local refs.
  if [ -n "$base" ] && [ -n "$(git -C "$p" ls-remote --heads origin "refs/heads/$base" 2>/dev/null)" ]; then
    ok "repo $a: $p, origin/$base exists"
  else
    bad "repo $a: origin/$base not found on the remote ($p)"
  fi
done

exit "$failed"

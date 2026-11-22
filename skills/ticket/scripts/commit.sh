#!/usr/bin/env bash
# commit.sh <KEY> <repo-alias> [message]
# Commit what is staged in the repo with the message from commitPattern
# (placeholders: {author}, {ticketKey}, {ticketSummary}, {message}). Nothing else is
# added to the message: no trailers, no co-author lines.
# Prints the new commit's short hash and message.
set -euo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
. "$here/lib.sh"
need_cmd git

[ $# -ge 2 ] && [ $# -le 3 ] || die "usage: commit.sh <KEY> <repo-alias> [message]"
key="$1"; alias="$2"; note="${3:-}"
require_key "$key"
p="$(ticket_repo_path "$key" "$alias")"
branch="$(branch_name "$key")"
base="$(ticket_base "$key")"

is_git_repo "$p" || die "$alias: no worktree for $key at $p (run branch.sh first)"
current="$(git -C "$p" symbolic-ref --quiet --short HEAD)" || die "$alias: HEAD is detached"
[ "$current" = "$branch" ] || die "$alias: on branch '$current', expected ticket branch '$branch'"
[ "$current" != "$base" ] || die "$alias: refusing to commit on the base branch '$base'"
git -C "$p" diff --cached --quiet && die "$alias: nothing staged; git add the files first"

pattern="$(cfg .commitPattern)"
[ -n "$pattern" ] || pattern="{ticketKey}: {message}"
summary=""
case "$pattern" in
  *"{ticketSummary}"*)
    summary="$("$here/jira.sh" get "$key" | jq -r '.summary')"
    [ -n "$summary" ] || die "could not read the summary of $key from Jira"
    ;;
esac
case "$pattern" in
  *"{message}"*) [ -n "$note" ] || die "commitPattern uses {message}; pass a message" ;;
esac
author="$(author_for "$pattern")"
msg="$(render "$pattern" author "$author" ticketKey "$key" ticketSummary "$summary" message "$note" | mask_emails)"

# --cleanup=verbatim keeps the message exactly as rendered.
git -C "$p" commit --quiet --cleanup=verbatim -m "$msg" || die "$alias: git commit failed"
git -C "$p" log -1 --format='%h %s'

#!/usr/bin/env bash
# pr.sh <KEY> <repo-alias> [body-file]
# Push the ticket branch and open a PR against the base branch.
# Prints the PR URL as the only thing on stdout. Safe to rerun: if an open PR
# already exists for the branch, pushes and prints its URL.
# Placeholders ({author}, {ticketKey}, {ticketSummary}, {ticketUrl}) in the body file are filled in.
set -euo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
. "$here/lib.sh"
need_cmd git gh

[ $# -ge 2 ] && [ $# -le 3 ] || die "usage: pr.sh <KEY> <repo-alias> [body-file]"
key="$1"; alias="$2"; body_file="${3:-}"
require_key "$key"
p="$(ticket_repo_path "$key" "$alias")"
branch="$(branch_name "$key")"
base="$(ticket_base "$key")"
[ -z "$body_file" ] || [ -f "$body_file" ] || die "body file not found: $body_file"

is_git_repo "$p" || die "$alias: no worktree for $key at $p (run branch.sh first)"
cd "$p"
current="$(git symbolic-ref --quiet --short HEAD)" || die "$alias: HEAD is detached"
[ "$current" = "$branch" ] || die "$alias: on branch '$current', expected ticket branch '$branch'"
[ "$current" != "$base" ] || die "$alias: refusing to open a PR from the base branch '$base'"
git_clean "$p" || die "$alias: uncommitted or untracked changes; commit them first"

existing="$(gh pr list --head "$branch" --state open --json url --jq '.[0].url // empty')" \
  || die "$alias: gh pr list failed"
if [ -n "$existing" ]; then
  git push --quiet -u origin "$branch" >&2 || die "$alias: git push failed"
  info "$alias: PR already open, pushed latest commits"
  printf '%s\n' "$existing"
  exit 0
fi

git fetch --quiet origin "$base" || die "$alias: could not fetch origin/$base"
ahead="$(git rev-list --count "origin/$base..HEAD")"
[ "$ahead" -gt 0 ] || die "$alias: no commits ahead of origin/$base"

summary="$("$here/jira.sh" get "$key" | jq -r '.summary')"
[ -n "$summary" ] || die "could not read the summary of $key from Jira"
url="$(ticket_url "$key")"
title_pat="$(cfg .prTitlePattern)"
[ -n "$title_pat" ] || die "prTitlePattern is not set in config"
author="$(author_for "$title_pat")"
title="$(render "$title_pat" author "$author" ticketKey "$key" ticketSummary "$summary" ticketUrl "$url" | mask_emails)"

body_tmp="$(mktemp)"
trap 'rm -f "$body_tmp"' EXIT
if [ -n "$body_file" ]; then
  render "$(cat "$body_file")" author "$author" ticketKey "$key" ticketSummary "$summary" ticketUrl "$url" prTitle "$title" | mask_emails > "$body_tmp"
else
  printf '%s\n' "$url" > "$body_tmp"
fi

git push --quiet -u origin "$branch" >&2 || die "$alias: git push failed"

draft=""
[ "$(cfg .pr.draft)" != "true" ] || draft="--draft"
out="$(gh pr create --base "$base" --head "$branch" --title "$title" --body-file "$body_tmp" $draft)" \
  || die "$alias: gh pr create failed"
pr_url="$(printf '%s\n' "$out" | grep -Eo 'https://[^[:space:]]+/pull/[0-9]+' | tail -n 1)"
[ -n "$pr_url" ] || die "$alias: could not find the PR URL in gh output: $out"
info "$alias: opened $pr_url"
printf '%s\n' "$pr_url"

#!/usr/bin/env bash
# pr-review.sh <KEY>: prepare everything the PR reviewer agent reads, as local
# files under <worktreeRoot>/_pr-review/<KEY>/ (inside the session's working
# directory, so the reviewer needs no Bash and no extra permissions):
#   ticket.json           the Jira ticket (jira.sh get)
#   <repo-folder>.diff    the PR's diff: merge-base with origin/<base> .. HEAD
#   context.json          {key, base, agent_rules, ticket, repos: [{alias,
#                         worktree, branch, pr_url, diff, guidance, unpushed,
#                         dirty}]}
# Prints context.json. Read-only on GitHub: it only reads PR URLs, and never
# posts, comments or reviews anything.
set -euo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
. "$here/lib.sh"
need_cmd git gh jq

[ $# -eq 1 ] || die "usage: pr-review.sh <KEY>"
key="$1"
require_key "$key"

wts="$("$here/worktree.sh" list | jq -c --arg k "$key" '[.[] | select(.ticket == $k)]')"
n="$(jq 'length' <<<"$wts")"
[ "$n" -gt 0 ] || die "$key has no worktrees; run branch.sh <KEY> <alias> first"
base="$(ticket_base "$key")"
[ -n "$base" ] || die "$key has no stored base; run resolve-base.sh first"

dir="$(worktree_root)/_pr-review/$key"
rm -rf "$dir"
mkdir -p "$dir"
"$here/jira.sh" get "$key" > "$dir/ticket.json"

repos="[]"
i=0
while [ "$i" -lt "$n" ]; do
  w="$(jq -c ".[$i]" <<<"$wts")"
  i=$((i + 1))
  alias="$(jq -r .repo <<<"$w")"
  wt="$(jq -r .path <<<"$w")"
  branch="$(jq -r .branch <<<"$w")"
  folder="$(basename "$wt")"
  git -C "$wt" fetch --quiet origin "$base" 2>/dev/null || true
  mb="$(git -C "$wt" merge-base "origin/$base" HEAD)" || die "$alias: can't find where $key branched off origin/$base"
  # Committed work only: that is what the PR shows.
  git -C "$wt" diff "$mb" HEAD > "$dir/$folder.diff"
  [ -s "$dir/$folder.diff" ] || { rm -f "$dir/$folder.diff"; continue; }
  url="$(cd "$wt" && gh pr list --head "$branch" --state open --json url --jq '.[0].url // ""')" \
    || die "$alias: gh pr list failed"
  # Repo guidance the reviewer checks the change against.
  guidance="$(cd "$wt" && find . -maxdepth 4 \( -name node_modules -o -name .git \) -prune -o \
      \( -name AGENTS.md -o -name CLAUDE.md \) -type f -print 2>/dev/null \
    | sed "s#^\./#$wt/#" | jq -R . | jq -sc .)"
  repos="$(jq -c --arg a "$alias" --arg w "$wt" --arg b "$branch" --arg u "$url" --arg d "$dir/$folder.diff" \
      --argjson g "$guidance" --argjson x "$w" \
    '. + [{alias: $a, worktree: $w, branch: $b, pr_url: $u, diff: $d, guidance: $g,
           unpushed: $x.unpushed, dirty: $x.dirty}]' <<<"$repos")"
done
[ "$(jq 'length' <<<"$repos")" -gt 0 ] || die "$key: no committed changes against origin/$base"

jq -n --arg k "$key" --arg b "$base" --arg r "$WF_SKILL_DIR/AGENT_RULES.md" \
  --arg t "$dir/ticket.json" --argjson repos "$repos" \
  '{key: $k, base: $b, agent_rules: $r, ticket: $t, repos: $repos}' > "$dir/context.json"
cat "$dir/context.json"

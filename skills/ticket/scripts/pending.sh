#!/usr/bin/env bash
# pending.sh: tickets from `jira.sh list` that have no PR in any configured repo.
# Adds state: "new" (no branch anywhere) or "branch-exists" (resume).
# A ticket with a PR in any state (open, merged, closed) is excluded.
# Repos whose path does not exist are skipped.
set -euo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
. "$here/lib.sh"
need_cmd git gh

tickets="$("$here/jira.sh" list)"

# Configured repos that exist locally.
repos=""
for a in $(repo_aliases); do
  p="$(repo_path "$a")"
  if ! is_git_repo "$p"; then
    info "pending: skipping $a ($p is not a git repository)"
    continue
  fi
  repos="$repos $a"
done
[ -n "$repos" ] || die "none of the configured repos exist locally"

result="[]"
n="$(jq 'length' <<<"$tickets")"
i=0
while [ "$i" -lt "$n" ]; do
  t="$(jq -c ".[$i]" <<<"$tickets")"
  i=$((i + 1))
  key="$(jq -r '.key' <<<"$t")"
  branch="$(branch_name "$key")"
  has_pr=""
  has_branch=""
  for a in $repos; do
    p="$(repo_path "$a")"
    prs="$(cd "$p" && gh pr list --head "$branch" --state all --json url --limit 1)" \
      || die "gh pr list failed in $a ($p)"
    if [ "$(jq 'length' <<<"$prs")" -gt 0 ]; then
      has_pr=1
      break
    fi
    if [ -z "$has_branch" ]; then
      if git -C "$p" show-ref --verify --quiet "refs/heads/$branch"; then
        has_branch=1
      else
        # Ask GitHub over HTTPS (like the PR check) rather than git over SSH.
        remote="$(remote_branch_count "$p" "$branch")" \
          || die "could not check remote branches in $a ($p)"
        [ "$remote" = 0 ] || has_branch=1
      fi
    fi
  done
  [ -z "$has_pr" ] || continue
  if [ -n "$has_branch" ]; then state="branch-exists"; else state="new"; fi
  result="$(jq -c --argjson t "$t" --arg s "$state" '. + [$t + {state: $s}]' <<<"$result")"
done

jq . <<<"$result"

#!/usr/bin/env bash
# resolve-base.sh <KEY>
# Work out the base branch for a ticket and store it for this run.
#   1. WF_BASE (from --base) wins                       -> source "override"
#   2. else a stacked ticket: it "is blocked by" (jira.stackLinkTypes, default
#      Blocks) exactly one ticket whose branch is on GitHub and not merged:
#      that branch, and the PR is stacked on it         -> source "stacked"
#   3. else the first Epic up the parent chain           -> source "epic"   (branch = Epic key)
#   4. else defaultBase from config (main)               -> source "default"
# Prints {base, source, chain: [{key, type, summary}, ...], epic, stacked_on};
# chain runs from the ticket up to the Epic, or to the last ancestor when there
# is no Epic. Two unmerged blockers is ambiguous and fails (use --base).
#
# A resumed ticket (its branch already exists in a repo) reuses the stored
# base, so the PR goes where the branch was cut from even if the ticket was
# re-parented since. A Jira failure fails the script; it never falls back to
# defaultBase.
set -euo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
. "$here/lib.sh"

[ $# -eq 1 ] || die "usage: resolve-base.sh <KEY>"
key="$1"
require_key "$key"
state="$(ticket_state_file "$key")"
max_levels=6

epic_type="$(cfg .jira.epicType)"
[ -n "$epic_type" ] || epic_type="Epic"

# Reuse the stored result for a resume (no override, state present, and the
# ticket branch exists locally in some repo).
if [ -z "${WF_BASE:-}" ] && [ -s "$state" ] && jq -e '.base // empty' "$state" >/dev/null; then
  branch="$(branch_name "$key")"
  for a in $(repo_aliases); do
    p="$(repo_path "$a")"
    is_git_repo "$p" || continue
    if git -C "$p" show-ref --verify --quiet "refs/heads/$branch" \
      || git -C "$p" show-ref --verify --quiet "refs/remotes/origin/$branch"; then
      jq '{base, source, chain, epic, stacked_on, reused: true}' "$state"
      exit 0
    fi
  done
fi

chain="[]"
links="[]"
base=""
source=""
cur="$key"
level=0
while [ -n "$cur" ]; do
  level=$((level + 1))
  [ "$level" -le "$max_levels" ] || die "$key: parent chain is deeper than $max_levels levels (at $cur); check the hierarchy in Jira"
  issue="$(jira_api GET "/rest/api/3/issue/$cur?fields=summary,issuetype,parent,issuelinks")"
  [ "$cur" != "$key" ] || links="$(jq -c '.fields.issuelinks // []' <<<"$issue")"
  item="$(jq -c '{key, type: .fields.issuetype.name, summary: .fields.summary}' <<<"$issue")"
  [ "$(jq -r '.type // empty' <<<"$item")" != "" ] || die "$cur: Jira returned no issue type"
  chain="$(jq -c --argjson i "$item" '. + [$i]' <<<"$chain")"
  if [ "$(jq -r '.type' <<<"$item")" = "$epic_type" ] && [ "$cur" != "$key" ]; then
    base="$cur"
    source="epic"
    break
  fi
  cur="$(jq -r '.fields.parent.key // empty' <<<"$issue")"
done

epic=""
[ "$source" != "epic" ] || epic="$base"
if [ -z "$base" ]; then
  base="$(default_base)"
  source="default"
fi
# Support tickets (mode.sh -> investigate) fix what production runs: always
# defaultBase, whatever the parent chain says; no stacking. --base still wins.
support=""
if [ -s "$state" ] && [ "$(jq -r '.mode // ""' "$state")" = investigate ]; then
  base="$(default_base)"; source="support"; support=1
fi

# Stacking: a blocker whose branch is still live: on GitHub and not merged
# into what this ticket would otherwise build from (its Epic branch, or the
# default base) nor into the default base (main).
#
# blocker_merged <repo> <branch>: succeeds when the branch counts as merged:
#   - its tip is contained in origin/<fallback> or origin/<defaultBase>
#     (merge commits, fast-forwards, direct merges without a PR), or
#   - it has a PR merged into one of those (covers squash merges, whose
#     commits never appear in the base's history).
# A PR merged into some other branch (e.g. its own parent in a stack) does not
# count: that code isn't in the base yet. Any git/GitHub failure is fatal.
blocker_merged() {
  local p="$1" br="$2" t prs
  git -C "$p" fetch --quiet origin "+refs/heads/$br:refs/remotes/origin/$br" \
    || die "$key: could not fetch $br in $(basename "$p")"
  for t in $merge_targets; do
    git -C "$p" fetch --quiet origin "+refs/heads/$t:refs/remotes/origin/$t" 2>/dev/null || continue
    git -C "$p" merge-base --is-ancestor "origin/$br" "origin/$t" && return 0
  done
  prs="$(cd "$p" && gh pr list --head "$br" --state merged --json baseRefName)" \
    || die "$key: could not check PRs of $br on GitHub ($(basename "$p"))"
  for t in $merge_targets; do
    jq -e --arg t "$t" 'any(.[]; .baseRefName == $t)' <<<"$prs" >/dev/null && return 0
  done
  return 1
}

stacked="null"
fallback="$base"
merge_targets="$fallback"
d="$(default_base)"
[ "$d" = "$fallback" ] || merge_targets="$merge_targets $d"
if [ -z "${WF_BASE:-}" ] && [ -z "$support" ]; then
  types="$(jq -c '.jira.stackLinkTypes // ["Blocks"]' "$WF_CONFIG")"
  live="[]"
  for b in $(jq -r --argjson t "$types" '.[] | select((.type.name as $n | $t | index($n)) and .inwardIssue) | .inwardIssue.key' <<<"${links:-[]}"); do
    bbranch="$(branch_name "$b")"
    found=""
    for a in $(repo_aliases); do
      p="$(repo_path "$a")"
      is_git_repo "$p" || continue
      n="$(remote_branch_count "$p" "$bbranch")" || die "$key: could not check branch $bbranch of blocker $b on GitHub ($(basename "$p"))"
      [ "$n" != 0 ] || continue
      blocker_merged "$p" "$bbranch" || found="$found $a"
    done
    [ -z "$found" ] || live="$(jq -c --arg k "$b" --arg br "$bbranch" --arg r "$found" \
      --arg s "$(jq -r --arg k "$b" '.[] | select(.inwardIssue.key == $k) | .inwardIssue.fields.summary // ""' <<<"$links" | head -n 1)" \
      '. + [{key: $k, branch: $br, summary: $s, repos: ($r | split(" ") | map(select(. != "")))}]' <<<"$live")"
  done
  case "$(jq 'length' <<<"$live")" in
    0) ;;
    1) stacked="$(jq -c '.[0]' <<<"$live")"; base="$(jq -r '.branch' <<<"$stacked")"; source="stacked" ;;
    *) die "$key is blocked by $(jq -r 'map(.key) | join(" and ")' <<<"$live"), all unmerged; pick one with --base <branch>" ;;
  esac
fi

if [ -n "${WF_BASE:-}" ]; then
  base="$WF_BASE"
  source="override"
fi

result="$(jq -n --arg b "$base" --arg s "$source" --argjson c "$chain" --arg e "$epic" --argjson st "$stacked" \
  '{base: $b, source: $s, chain: $c, epic: (if $e == "" then null else $e end), stacked_on: $st}')"
mkdir -p "$(dirname "$state")"
# Merge, so other ticket state (status, repos, timestamps) is kept.
if [ -s "$state" ]; then
  jq --argjson r "$result" '. + $r | del(.reused)' "$state" > "$state.tmp"
else
  printf '%s\n' "$result" > "$state.tmp"
fi
mv "$state.tmp" "$state"
printf '%s\n' "$result"

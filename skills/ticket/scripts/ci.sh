#!/usr/bin/env bash
# ci.sh <KEY> <repo-alias>
# Wait for the CI checks on the ticket's open PR to finish, then report.
# stdout: JSON {status: "pass"|"fail"|"none", pr, checks: [{name, bucket, link}],
#               failed: [{name, link, log}]}   (log = tail of the failed job's log)
# Exit 0 when everything passed (or the repo has no checks), 1 on any failure
# or timeout. Waits up to ci.timeoutMinutes (default 30); polls every 30s.
# It can take a while: run it in the background and wait for it.
set -euo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
. "$here/lib.sh"
need_cmd gh

[ $# -eq 2 ] || die "usage: ci.sh <KEY> <repo-alias>"
key="$1"; alias="$2"
require_key "$key"
# Recorded so cleanup.sh can stop a wait that is still going when the run ends.
"$here/proc.sh" register "$key" "ci-$alias" "$$" >/dev/null 2>&1 || true
trap '"$here/proc.sh" unregister "$key" "ci-$alias" >/dev/null 2>&1 || true' EXIT
p="$(ticket_repo_path "$key" "$alias")"
branch="$(branch_name "$key")"
is_git_repo "$p" || die "$alias: no worktree for $key at $p (run branch.sh first)"
cd "$p"

pr="$(gh pr list --head "$branch" --state open --json url --jq '.[0].url // empty')" \
  || die "$alias: gh pr list failed"
[ -n "$pr" ] || die "$alias: no open PR for branch $branch"

timeout_min="$(cfg .ci.timeoutMinutes)"
case "$timeout_min" in ''|*[!0-9]*) timeout_min=30 ;; esac
poll="${WF_CI_POLL_SECONDS:-30}"
deadline=$(( $(date +%s) + timeout_min * 60 ))
grace=$(( $(date +%s) + ${WF_CI_GRACE_SECONDS:-120} ))   # checks take a moment to register after a push
head_sha="$(git rev-parse HEAD)"

while :; do
  err="$(mktemp)"
  if checks="$(gh pr checks "$pr" --json name,bucket,link,workflow 2>"$err")"; then :; else
    # gh exits non-zero while checks are pending or failed; the JSON is still valid.
    if ! jq -e 'type == "array"' <<<"${checks:-}" >/dev/null 2>&1; then
      if grep -qi "no checks reported" "$err"; then
        checks="[]"
      else
        msg="$(tail -n 1 "$err")"; rm -f "$err"
        die "$alias: gh pr checks failed: $msg"
      fi
    fi
  fi
  rm -f "$err"

  total="$(jq 'length' <<<"$checks")"
  pending="$(jq '[.[] | select(.bucket == "pending")] | length' <<<"$checks")"
  if [ "$total" -eq 0 ] && [ "$(date +%s)" -lt "$grace" ]; then
    info "ci: waiting for checks to start on $pr"
  elif [ "$total" -gt 0 ] && [ "$pending" -gt 0 ]; then
    info "ci: $pending of $total checks still running on $pr"
  else
    break
  fi
  if [ "$(date +%s)" -ge "$deadline" ]; then
    jq -n --arg pr "$pr" --argjson c "$checks" '{status: "timeout", pr: $pr, checks: $c, failed: []}'
    die "$alias: CI still running after $timeout_min min ($pr)"
  fi
  sleep "$poll"
done

if [ "$total" -eq 0 ]; then
  jq -n --arg pr "$pr" '{status: "none", pr: $pr, checks: [], failed: []}'
  info "ci: no checks reported for $pr"
  exit 0
fi

failed="[]"
while IFS= read -r c; do
  [ -n "$c" ] || continue
  name="$(jq -r '.name' <<<"$c")"
  link="$(jq -r '.link // ""' <<<"$c")"
  log=""
  job="$(printf '%s' "$link" | sed -nE 's#.*/actions/runs/[0-9]+/job/([0-9]+).*#\1#p')"
  if [ -n "$job" ]; then
    # Lines look like "<job>\t<step>\t<timestamp> <text>"; keep "[step] text" and
    # drop colour codes so the excerpt is readable.
    log="$(gh run view --job "$job" --log-failed 2>/dev/null \
      | sed -E $'s/\x1b\\[[0-9;]*m//g; s/\\^\\[\\[[0-9;]*m//g; s/^[^\t]*\t([^\t]*)\t[0-9T:.-]+Z ?/[\\1] /' \
      | tail -n "${WF_CI_LOG_LINES:-80}" || true)"
  fi
  failed="$(jq -c --arg n "$name" --arg l "$link" --arg g "$log" '. + [{name: $n, link: $l, log: $g}]' <<<"$failed")"
done < <(jq -c '.[] | select(.bucket == "fail" or .bucket == "cancel")' <<<"$checks")

if [ "$(jq 'length' <<<"$failed")" -gt 0 ]; then
  jq -n --arg pr "$pr" --argjson c "$checks" --argjson f "$failed" \
    '{status: "fail", pr: $pr, checks: [$c[] | {name, bucket, link}], failed: $f}'
  info "ci: $(jq 'length' <<<"$failed") check(s) failed on $pr (head $head_sha)"
  exit 1
fi

jq -n --arg pr "$pr" --argjson c "$checks" '{status: "pass", pr: $pr, checks: [$c[] | {name, bucket, link}], failed: []}'
info "ci: all $total checks passed on $pr"

#!/usr/bin/env bash
# Investigate mode: detection (mode.sh), the read-only reference copy
# (worktree.sh ref), the SQL rules and rounds (queries.sh), the support base
# (resolve-base.sh), customer-data masking, jira.sh comment, report columns.
set -euo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
T="$(mktemp -d)"
trap 'rm -rf "$T"' EXIT
fails=0
pass() { echo "ok   $*"; }
fail() { echo "FAIL $*"; fails=$((fails + 1)); }
g() { git -c user.email=t@t -c user.name=t "$@"; }

mkdir -p "$T/skill/scripts" "$T/bin" "$T/issues"
cp "$here/../skills/ticket/scripts/"*.sh "$T/skill/scripts/"
chmod +x "$T/skill/scripts/"*.sh
S="$T/skill/scripts"

# Jira stub (curl): serves /issue/<KEY> from fixtures; records POST bodies.
issue() { # issue <key> <type> <description> [parent] [labels-json] [epic-type?]
  jq -n --arg k "$1" --arg t "$2" --arg d "$3" --arg p "${4:-}" --argjson l "${5:-[]}" \
    '{key: $k, fields: ({summary: "S \($k)", issuetype: {name: $t}, status: {name: "To Do"}, description: $d,
      labels: $l, components: [], comment: {comments: []}, attachment: []}
      + (if $p == "" then {} else {parent: {key: $p, fields: {summary: "P"}}} end))}' > "$T/issues/$1.json"; }
cat > "$T/bin/curl" <<EOF
#!/usr/bin/env bash
data=""; url=""; method=GET
while [ \$# -gt 0 ]; do case "\$1" in --data-binary) data="\$2"; shift ;; -X) method="\$2"; shift ;; https://*) url="\$1" ;; esac; shift; done
cat >/dev/null
if [ "\$method" = POST ]; then printf '%s' "\$data" > "$T/posted.json"; printf '{"id":"777"}\n201'; exit 0; fi
k="\$(printf '%s' "\$url" | sed -E 's#.*/issue/([A-Z0-9-]+).*#\\1#')"
if [ -f "$T/issues/\$k.json" ]; then cat "$T/issues/\$k.json"; printf '\n200'; else printf '{"errorMessages":["nope"]}\n404'; fi
EOF
chmod +x "$T/bin/curl"
issue MTP-10817 Bug $'h4. HubSpot linked tickets:\n* [Other - no voucher (Ticket ID: 1)|https://app.hubspot.com/x]\nThe user requested the voucher' MTP-8384
issue MTP-8384 Story "Support bucket" MTP-9000
issue MTP-9000 Epic "Support epic"
issue MTP-20 Task "Customer issue, no panel" MTP-21
issue MTP-21 Story "Under support" MTP-8384
issue MTP-30 Story "Build the carousel" MTP-10741
issue MTP-10741 Epic "TOF"
issue MTP-31 Bug "A feature bug" MTP-10741 '["support"]'

# Repo with a remote: main and an Epic branch; the developer's checkout on another branch, dirty.
g init -q --bare "$T/manara-backend.git"; g clone -q "$T/manara-backend.git" "$T/manara-backend" 2>/dev/null
(cd "$T/manara-backend" && g commit -q --allow-empty -m init && g branch -M main && g push -q origin main \
  && g checkout -q -b MTP-10741 && g commit -q --allow-empty -m epic && g push -q origin MTP-10741 \
  && g checkout -q -b dev-branch && echo wip > wip.txt) 2>/dev/null
cat > "$T/config.json" <<EOF
{ "defaultBase": "main", "worktreeRoot": "$T/wt", "branchPattern": "{ticketKey}",
  "jira": { "site": "https://example.atlassian.net", "epicType": "Epic" },
  "investigate": { "match": { "descriptionContains": ["HubSpot linked tickets"], "issueTypes": [], "labels": ["support"], "ancestorKeys": ["MTP-8384"] },
                   "maxQueryRounds": 2, "schema": "lite" },
  "repos": { "be": { "path": "$T/manara-backend" } } }
EOF
export PATH="$T/bin:$PATH" WF_CONFIG="$T/config.json" WF_ENV_FILE="$T/none.env" WF_STATE_DIR="$T/state" JIRA_EMAIL=x JIRA_API_TOKEN=y
M="$S/mode.sh"
mode() { bash "$M" "$@" | jq -r '.mode'; }

# --- detection
[ "$(mode MTP-10817 --detect-only)" = investigate ] && pass "MTP-10817 (HubSpot panel): support ticket" || fail "panel"
[ "$(bash "$M" MTP-20 --detect-only | jq -r .reason)" = "under MTP-8384" ] && pass "ticket under MTP-8384 (two levels up): support ticket" || fail "ancestor"
[ "$(mode MTP-31 --detect-only)" = investigate ] && pass "configured label: support ticket" || fail "label"
[ "$(mode MTP-30 --detect-only)" = implement ] && pass "feature ticket: normal pipeline" || fail "feature"
[ ! -e "$T/state/tickets/MTP-30.json" ] && pass "--detect-only stores nothing" || fail "detect-only stored"
[ "$(mode MTP-30 --investigate)" = investigate ] && [ "$(mode MTP-30)" = investigate ] && pass "--investigate forces it, and a resumed run keeps it" || fail "force/resume"
[ "$(mode MTP-30 --implement)" = implement ] && [ "$(mode MTP-30)" = implement ] && pass "--implement replaces the stored mode" || fail "implement override"

# --- support tickets build from production
bash "$M" MTP-10817 >/dev/null
issue MTP-10817 Bug "h4. HubSpot linked tickets:" MTP-10741   # even under an Epic
[ "$(bash "$S/resolve-base.sh" MTP-10817 | jq -r '.base + " " + .source')" = "main support" ] && pass "support ticket base: defaultBase, whatever the parents say" || fail "support base"
[ "$(WF_BASE=hotfix bash "$S/resolve-base.sh" MTP-10817 | jq -r '.base + " " + .source')" = "hotfix override" ] && pass "--base still overrides" || fail "support override"

# --- read-only reference copy at origin/main, the developer's checkout untouched
before="$(cd "$T/manara-backend" && git symbolic-ref --short HEAD && git status --porcelain)"
out="$(bash "$S/worktree.sh" ref be 2>/dev/null)"
ref="$(jq -r '.[0].path' <<<"$out")"
[ "$ref" = "$T/wt/_ref/manara-backend" ] && [ "$(git -C "$ref" rev-parse HEAD)" = "$(git -C "$T/manara-backend" rev-parse origin/main)" ] \
  && ! git -C "$ref" symbolic-ref -q HEAD >/dev/null && pass "reference copy detached at origin/main" || fail "ref: $out"
[ "$(cd "$T/manara-backend" && git symbolic-ref --short HEAD && git status --porcelain)" = "$before" ] && pass "The developer's checkout (other branch, dirty) untouched" || fail "checkout touched"
(cd "$T/manara-backend" && g stash -q -u && g checkout -q main && g commit -q --allow-empty -m "prod fix" && g push -q origin main && g checkout -q dev-branch && g stash pop -q) 2>/dev/null
bash "$S/worktree.sh" ref be >/dev/null 2>&1
[ "$(git -C "$ref" log -1 --format=%s)" = "prod fix" ] && pass "refreshed to the new origin/main" || fail "refresh"
[ -z "$(bash "$S/worktree.sh" list | jq -r '.[].ticket')" ] && pass "reference copies aren't ticket worktrees (list, cleanup)" || fail "ref listed"

# --- query rounds
Q="$S/queries.sh"
good="$T/good.sql"; bad="$T/bad.sql"
printf '%s\n' "-- Q1. Does the request exist? H1 confirmed if a row exists." \
  "SELECT lite.voucher_requests.id FROM lite.voucher_requests WHERE lite.voucher_requests.user_id = 7 LIMIT 5;" > "$good"
printf '%s\n' "-- Q1. all (H1)" "SELECT * FROM lite.voucher_requests v;" > "$bad"
{ bash "$Q" save MTP-10817 1 "$bad" >/dev/null 2>&1 && fail "bad batch saved"; } || pass "a batch breaking the rules is refused"
[ ! -e "$T/state/tickets/MTP-10817.d/queries-round-1.sql" ] && pass "refused batch not saved" || fail "refused saved"
out="$(bash "$Q" save MTP-10817 1 "$good")"
[ "$(jq -r '.round, .queries, .rounds_left' <<<"$out" | tr '\n' ' ')" = "1 1 1 " ] && [ -f "$T/state/tickets/MTP-10817.d/queries-round-1.sql" ] \
  && pass "round 1 saved as a .sql file" || fail "save: $out"
[ "$(jq -r .status "$T/state/tickets/MTP-10817.json")" = waiting-queries ] && pass "status waiting-queries (no run limit while waiting)" || fail "status"
{ bash "$Q" save MTP-10817 3 "$good" >/dev/null 2>&1 && fail "skipped round"; } || pass "rounds go in order"
bash "$Q" save MTP-10817 2 "$good" >/dev/null
{ bash "$Q" save MTP-10817 3 "$good" 2>&1 || true; } | grep -q "over investigate.maxQueryRounds (2); write the report" && pass "round cap: no third round" || fail "cap"
grep -q '"event":"queries_requested"' "$T/state/runs.jsonl" && ! grep -q "voucher_requests" "$T/state/runs.jsonl" \
  && pass "log has round counts, never query text" || fail "log content"
{ bash "$S/log.sh" queries_requested MTP-10817 '{"round":1,"count":1,"sql":"SELECT 1"}' 2>&1 || true; } | grep -q "round, count} only" && pass "log refuses query text" || fail "log text"

# --- customer data masked
bash "$S/log.sh" decision MTP-10817 '{"outcome":"report-only","note":"user jane.doe@example.com"}'
! grep -q "jane.doe@example.com" "$T/state/runs.jsonl" && grep -q "<email>" "$T/state/runs.jsonl" && pass "run log masks emails" || fail "log mask"
out="$(WF_DRY_RUN=1 bash "$S/notify.sh" waiting-report MTP-10817 "report for jane.doe@example.com")"
! echo "$out" | grep -q "jane.doe" && echo "$out" | grep -q "<email>" && pass "notifications mask emails" || fail "notify mask: $out"
{ bash "$S/log.sh" decision MTP-10817 '{"outcome":"maybe"}' 2>&1 || true; } | grep -q "decision needs" && pass "decision outcomes validated" || fail "decision validation"

# --- jira.sh comment: Markdown converted, posted once
printf '## Summary\nThe **sync** failed (see `Q1`).\n- Scope: 3 users\n' > "$T/report.md"
url="$(bash "$S/jira.sh" comment MTP-10817 "$T/report.md")"
[ "$url" = "https://example.atlassian.net/browse/MTP-10817?focusedCommentId=777" ] && [ "$(jq -r .body "$T/posted.json")" = $'h2. Summary\nThe *sync* failed (see {{Q1}}).\n* Scope: 3 users' ] \
  && pass "report posted as Jira wiki markup" || fail "comment: $url $(cat "$T/posted.json")"

# --- report columns
bash "$S/log.sh" investigation_started MTP-10817 '{"repos":["be"]}'
bash "$S/log.sh" finished MTP-10817 '{"outcome":"report-posted"}'
CLAUDE_PROJECTS_DIR="$T/none" bash "$S/report.sh" MTP-10817 | grep -E '^MTP-10817 +investigate +report-only .* report-posted' >/dev/null \
  && pass "report shows mode and decision" || fail "report: $(CLAUDE_PROJECTS_DIR="$T/none" bash "$S/report.sh" MTP-10817)"

[ "$fails" -eq 0 ] && echo "investigate_test: all passed" || { echo "investigate_test: $fails failed"; exit 1; }

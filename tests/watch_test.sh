#!/usr/bin/env bash
# Tests watch.sh --once (Phase 2 guardrails) in dry-run mode, with stubbed
# pending.sh, jira.sh, resolve-base.sh, worktree.sh and gh.
set -euo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
T="$(mktemp -d)"
trap 'kill $(jobs -p) 2>/dev/null || true; rm -rf "$T"' EXIT
fails=0
pass() { echo "ok   $*"; }
fail() { echo "FAIL $*"; fails=$((fails + 1)); }

mkdir -p "$T/skill/scripts" "$T/bin" "$T/jira"
cp "$here/../skills/ticket/scripts/"*.sh "$T/skill/scripts/"
cp "$here/stub_resolve.sh" "$T/skill/scripts/resolve-base.sh"
cat > "$T/skill/scripts/pending.sh" <<EOF
#!/usr/bin/env bash
if [ -f "$T/fail" ]; then echo "pending.sh: Jira GET returned HTTP 401" >&2; exit 1; fi
cat "$T/pending.json"
EOF
cat > "$T/skill/scripts/jira.sh" <<EOF
#!/usr/bin/env bash
echo "\$2" >> "$T/jira-calls"
if [ -f "$T/jira/\$2.json" ]; then cat "$T/jira/\$2.json"
else echo '{"description":"do the thing","labels":[],"comments":[],"attachments":[]}'; fi
EOF
cat > "$T/skill/scripts/worktree.sh" <<EOF
#!/usr/bin/env bash
echo "\$*" >> "$T/worktree-calls"
EOF
cat > "$T/bin/gh" <<EOF
#!/usr/bin/env bash
case "\$1 \$2" in
  "auth status") exit 0 ;;
  "api "*) [ -f "$T/no-base" ] && echo 0 || echo 1 ;;
  "pr list") h=""; while [ \$# -gt 0 ]; do [ "\$1" = --head ] && h="\$2"; shift; done
             cat "$T/prs-\$h" 2>/dev/null || echo '[]' ;;
  *) echo '[]' ;;
esac
EOF
chmod +x "$T/skill/scripts/"*.sh "$T/bin/gh"
git init -q "$T/manara-frontend"
cat > "$T/skill/config.json" <<EOF
{ "watch": { "terminal": "Terminal", "maxConcurrent": 2, "maxRunMinutes": 1, "skipLabel": "no-agent" },
  "worktreeRoot": "$T/wt", "defaultRepos": ["fe"], "branchPattern": "{ticketKey}",
  "repos": { "fe": { "path": "$T/manara-frontend" } } }
EOF
export PATH="$T/bin:$PATH" WF_STATE_DIR="$T/state" WF_DRY_RUN=1 WF_DRY_RUN_RECORD=1 WF_ENV_FILE="$T/none.env"
W="$T/skill/scripts/watch.sh"
run() { bash "$W" --once 2>"$T/err"; }
tk() { printf '{"key":"%s","summary":"%s","state":"%s","updated":"%s"}' "$1" "$1 summary" "${2:-new}" "${3:-u1}"; }
pending() { local IFS=,; echo "[$*]" > "$T/pending.json"; }
session() { # session <KEY> <status> [status_since]: a live session for a ticket
  sleep 300 >/dev/null 2>&1 & local pid=$!
  mkdir -p "$T/state/locks/$1" "$T/state/tickets"; echo "$pid" > "$T/state/locks/$1/pid"
  jq -n --arg s "$2" --arg t "${3:-$(date -u +%Y-%m-%dT%H:%M:%SZ)}" '{status: $s, status_since: $t}' > "$T/state/tickets/$1.json"
  echo "$pid"
}
opened() { grep -c "would open" <<<"$1" || true; }
free_all() { local d; for d in "$T/state/locks"/*; do [ -d "$d" ] && { kill "$(cat "$d/pid")" 2>/dev/null || true; }; done; rm -rf "$T/state/locks"; }

# Cap: two new tickets start in one pass, the third waits.
pending "$(tk MTP-1)" "$(tk MTP-2)" "$(tk MTP-3)"
out="$(run)"
[ "$(opened "$out")" = 2 ] && echo "$out" | grep -q "cli.sh' MTP-1" && echo "$out" | grep -q "cli.sh' MTP-2" && pass "starts up to maxConcurrent (2) per pass" || fail "cap: $out"
echo "$out" | grep -q "title: MTP-1 started" && pass "notifies on start" || fail "notify start: $out"

# Those two are running now: nothing else starts.
session MTP-1 running >/dev/null; session MTP-2 waiting-plan >/dev/null
out="$(run)"
[ "$(opened "$out")" = 0 ] && grep -q "2 session(s) running (max 2)" "$T/err" && pass "cap respected while sessions run (waiting counts too)" || fail "cap while running: $out"
# One reaches pr-open: its slot frees up.
jq '.status = "pr-open"' "$T/state/tickets/MTP-2.json" > "$T/x" && mv "$T/x" "$T/state/tickets/MTP-2.json"
out="$(run)"
echo "$out" | grep -q "cli.sh' MTP-3" && pass "a session whose PR is open frees its slot" || fail "pr-open slot: $out"
out="$(run)"
[ "$(opened "$out")" = 0 ] && pass "never starts a ticket twice" || fail "twice: $out"

# A ticket that already has a live session (started by hand) is not duplicated.
free_all
session MTP-9 running >/dev/null
pending "$(tk MTP-9)"
out="$(run)"
[ "$(opened "$out")" = 0 ] && pass "no duplicate session for a ticket with a live lock" || fail "duplicate: $out"
free_all

# PAUSE: nothing starts.
pending "$(tk MTP-10)"
touch "$T/skill/PAUSE"
out="$(run)"
[ "$(opened "$out")" = 0 ] && grep -q "paused" "$T/err" && pass "PAUSE: nothing starts" || fail "pause: $out"
rm "$T/skill/PAUSE"
out="$(run)"
echo "$out" | grep -q "cli.sh' MTP-10" && pass "removing PAUSE resumes" || fail "unpause: $out"

# branch-exists: one notification, never started.
pending "$(tk MTP-11 branch-exists)"
out="$(run)"; out2="$(run)"
[ "$(opened "$out")" = 0 ] && echo "$out" | grep -q "already has a branch" && [ -z "$out2" ] && pass "branch-exists: notified once, not started" || fail "branch-exists: $out / $out2"

# Blocked (base missing): one notification, no retry until the ticket changes in Jira.
pending "$(tk MTP-12 new u1)"; touch "$T/no-base"
out="$(STUB_BASE=MTP-10741 run)"
echo "$out" | grep -q "MTP-12: base MTP-10741 not found in manara-frontend" && pass "blocked: notified with the reason" || fail "blocked: $out"
: > "$T/jira-calls"
out="$(run)"
[ -z "$out" ] && [ ! -s "$T/jira-calls" ] && pass "blocked: not retried or re-notified while unchanged" || fail "retry storm: $out / $(cat "$T/jira-calls")"
rm "$T/no-base"; pending "$(tk MTP-12 new u2)"
out="$(run)"
echo "$out" | grep -q "cli.sh' MTP-12" && pass "blocked: retried once the ticket changed in Jira" || fail "retry on change: $out"

# Ticket gate: skip label, and no context anywhere; attachments count.
echo '{"description":"x","labels":["no-agent"],"comments":[],"attachments":[]}' > "$T/jira/MTP-13.json"
echo '{"description":"","labels":[],"comments":[],"attachments":[]}' > "$T/jira/MTP-14.json"
echo '{"description":"","labels":[],"comments":[],"attachments":[{"filename":"mock.png"}]}' > "$T/jira/MTP-15.json"
pending "$(tk MTP-13)" "$(tk MTP-14)" "$(tk MTP-15)"
out="$(run)"
echo "$out" | grep -q "MTP-13: has the 'no-agent' label" && pass "skip label: not started, notified" || fail "skip label: $out"
echo "$out" | grep -q "MTP-14: no description, comments or attachments" && pass "no context: not started, notified" || fail "no context: $out"
echo "$out" | grep -q "cli.sh' MTP-15" && pass "attachments count as context" || fail "attachments context: $out"

# Run limit: a session *running* too long is stopped; one waiting on the developer is not.
free_all; pending
old="2026-01-01T00:00:00Z"
p1="$(session MTP-20 running "$old")"; p2="$(session MTP-21 waiting-review "$old")"
out="$(run)"
sleep 1
alive() { [ -n "$(ps -p "$1" -o stat= 2>/dev/null | grep -v Z)" ]; }
echo "$out" | grep -qx "title: MTP-20 blocked" && echo "$out" | grep -q "body: ran over 1 min" && ! alive "$p1" && pass "run limit: running session stopped and reported" || fail "run limit: $out"
alive "$p2" && ! echo "$out" | grep -q MTP-21 && pass "run limit: waiting session left alone" || fail "waiting killed"
free_all

# Cleanup: worktrees go once all PRs are merged/closed; kept while one is open.
mkdir -p "$T/wt/MTP-30/manara-frontend" "$T/wt/MTP-31/manara-frontend"
touch "$T/wt/MTP-30/manara-frontend/.git" "$T/wt/MTP-31/manara-frontend/.git"
echo '[{"state":"MERGED"}]' > "$T/prs-MTP-30"; echo '[{"state":"OPEN"}]' > "$T/prs-MTP-31"
: > "$T/worktree-calls"
run >/dev/null || true
grep -qx "remove MTP-30" "$T/worktree-calls" && grep -qx "remove MTP-31" "$T/worktree-calls" \
  && pass "cleanup after-pr (default): removed once a PR exists, open or merged" || fail "cleanup after-pr: $(cat "$T/worktree-calls")"
# A ticket with no PR yet, or with a live session, is left alone.
mkdir -p "$T/wt/MTP-32/manara-frontend" "$T/wt/MTP-33/manara-frontend"
touch "$T/wt/MTP-32/manara-frontend/.git" "$T/wt/MTP-33/manara-frontend/.git"
echo '[{"state":"OPEN"}]' > "$T/prs-MTP-33"; session MTP-33 pr-open >/dev/null
: > "$T/worktree-calls"; run >/dev/null || true
! grep -qE "MTP-3[23]" "$T/worktree-calls" && pass "cleanup: no PR yet or session still open: kept" || fail "cleanup kept: $(cat "$T/worktree-calls")"
free_all
# after-merge: an open PR keeps its worktree.
jq '.worktree.cleanup = "after-merge"' "$T/skill/config.json" > "$T/x" && mv "$T/x" "$T/skill/config.json"
: > "$T/worktree-calls"; run >/dev/null || true
grep -qx "remove MTP-30" "$T/worktree-calls" && ! grep -q "MTP-31" "$T/worktree-calls" && pass "cleanup after-merge: merged removed, open kept" || fail "cleanup after-merge: $(cat "$T/worktree-calls")"
jq 'del(.worktree)' "$T/skill/config.json" > "$T/x" && mv "$T/x" "$T/skill/config.json"

# Jira failure: notify once per distinct error.
touch "$T/fail"
if out="$(run)"; then fail "pending failure should exit non-zero"; else
  echo "$out" | grep -q "can't check Jira" && pass "Jira failure notified" || fail "fail notify: $out"
fi
out="$(run || true)"
[ -z "$out" ] && pass "same error not re-notified" || fail "re-notified: $out"
rm "$T/fail"

# Order: support tickets (investigate) first, then higher Jira priority.
free_all
jq '.watch.maxConcurrent = 1 | .investigate.match = {descriptionContains: ["HubSpot linked tickets"]}' "$T/skill/config.json" > "$T/x" && mv "$T/x" "$T/skill/config.json"
echo '{"description":"Build it","labels":[],"comments":[],"attachments":[]}' > "$T/jira/MTP-60.json"
echo '{"description":"h4. HubSpot linked tickets: ...","labels":[],"comments":[],"attachments":[]}' > "$T/jira/MTP-61.json"
echo '{"description":"h4. HubSpot linked tickets: ...","labels":[],"comments":[],"attachments":[]}' > "$T/jira/MTP-62.json"
printf '[%s,%s,%s]' \
  '{"key":"MTP-60","summary":"feature","state":"new","updated":"u1","priority_rank":1}' \
  '{"key":"MTP-61","summary":"support low","state":"new","updated":"u1","priority_rank":4}' \
  '{"key":"MTP-62","summary":"support high","state":"new","updated":"u1","priority_rank":2}' > "$T/pending.json"
out="$(run)"
[ "$(opened "$out")" = 1 ] && echo "$out" | grep -q "cli.sh' MTP-62" && pass "support ticket starts before a higher-priority feature ticket; higher priority first among support" || fail "order: $out"
jq '.watch.maxConcurrent = 2' "$T/skill/config.json" > "$T/x" && mv "$T/x" "$T/skill/config.json"

# Plain dry run records nothing.
rm -f "$T/state/watch-handled"; pending "$(tk MTP-40)"
WF_DRY_RUN_RECORD='' bash "$W" --once >/dev/null 2>&1
[ ! -s "$T/state/watch-handled" ] && pass "plain dry run records nothing" || fail "dry run recorded"

[ "$fails" -eq 0 ] && echo "watch_test: all passed" || { echo "watch_test: $fails failed"; exit 1; }

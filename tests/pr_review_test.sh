#!/usr/bin/env bash
# Tests the PR review step's mechanics: pr-review.sh (local files only, PR diff
# = committed work), the log events and the waiting-pr-review status (no
# watcher slot), and that the reviewer agent can't run commands.
set -euo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
T="$(mktemp -d)"
trap 'rm -rf "$T"' EXIT
fails=0
pass() { echo "ok   $*"; }
fail() { echo "FAIL $*"; fails=$((fails + 1)); }
g() { git -c user.email=t@t -c user.name=t "$@"; }

mkdir -p "$T/skill/scripts" "$T/bin"
cp "$here/../skills/ticket/scripts/"*.sh "$T/skill/scripts/"
cp "$here/stub_resolve.sh" "$T/skill/scripts/resolve-base.sh"
cat > "$T/skill/scripts/jira.sh" <<'EOF'
#!/usr/bin/env bash
jq -n --arg k "$2" '{key: $k, summary: "Checkbox", description: "Add a checkbox"}'
EOF
echo "rules" > "$T/skill/AGENT_RULES.md"
chmod +x "$T/skill/scripts/"*.sh
S="$T/skill/scripts"
# gh stub: records every call; pr list answers with a PR URL. Anything that
# could write to GitHub is recorded too, so the test can assert there was none.
cat > "$T/bin/gh" <<EOF
#!/usr/bin/env bash
echo "\$*" >> "$T/gh-calls"
case "\$1 \$2" in "pr list") echo "https://github.com/x/y/pull/9" ;; esac
EOF
chmod +x "$T/bin/gh"
for r in manara-frontend manara-backend; do
  g init -q --bare "$T/$r.git"; g clone -q "$T/$r.git" "$T/$r" 2>/dev/null
  (cd "$T/$r" && g commit -q --allow-empty -m init && g push -q origin HEAD:EPIC-1 2>/dev/null && g fetch -q)
done
cat > "$T/config.json" <<EOF
{ "worktreeRoot": "$T/wt", "branchPattern": "{ticketKey}",
  "repos": { "fe": { "path": "$T/manara-frontend" }, "be": { "path": "$T/manara-backend" } } }
EOF
export PATH="$T/bin:$PATH" WF_CONFIG="$T/config.json" WF_ENV_FILE="$T/none.env" WF_STATE_DIR="$T/state" WF_SKILL_DIR="$T/skill"

bash "$S/branch.sh" MTP-1 fe be >/dev/null 2>&1
FE="$T/wt/MTP-1/manara-frontend"
(cd "$FE" && mkdir -p src && echo "# fe rules" > AGENTS.md && echo "x" > src/a.ts && g add . && g commit -q -m "work" && echo wip >> src/a.ts)

out="$(bash "$S/pr-review.sh" MTP-1)"
D="$T/wt/_pr-review/MTP-1"
[ "$(jq -r .key <<<"$out")" = MTP-1 ] && [ "$(jq -r .base <<<"$out")" = EPIC-1 ] && pass "context: key and base" || fail "context: $out"
[ "$(jq -r '.repos | length' <<<"$out")" = 1 ] && pass "repo without changes left out" || fail "repos: $(jq -c .repos <<<"$out")"
[ "$(jq -r '.repos[0].pr_url' <<<"$out")" = "https://github.com/x/y/pull/9" ] && pass "PR URL found" || fail "pr_url"
grep -q "^+x" "$D/manara-frontend.diff" && ! grep -q "wip" "$D/manara-frontend.diff" && pass "diff is the committed work only (what the PR shows)" || fail "diff: $(cat "$D/manara-frontend.diff")"
[ "$(jq -r '.repos[0].dirty' <<<"$out")" = true ] && pass "uncommitted work flagged" || fail "dirty flag"
jq -r '.repos[0].guidance[]' <<<"$out" | grep -qx "$FE/AGENTS.md" && pass "repo guidance listed" || fail "guidance: $(jq -c '.repos[0].guidance' <<<"$out")"
[ "$(jq -r .summary "$D/ticket.json")" = Checkbox ] && [ "$(jq -r .agent_rules <<<"$out")" = "$T/skill/AGENT_RULES.md" ] && pass "ticket and agent rules for the reviewer" || fail "ticket/rules"
[ "$(cat "$D/context.json")" = "$out" ] && pass "context.json saved next to the diffs" || fail "context.json"
bash "$S/worktree.sh" list | jq -e 'all(.ticket != "_pr-review")' >/dev/null && pass "review folder not mistaken for a ticket" || fail "list"
grep -vE "^pr list " "$T/gh-calls" && fail "gh called for something other than pr list" || pass "GitHub: read-only (only pr list)"

# Nothing committed: refused clearly.
bash "$S/branch.sh" MTP-2 fe >/dev/null 2>&1
{ bash "$S/pr-review.sh" MTP-2 2>&1 || true; } | grep -q "no committed changes" && pass "no changes: clear error" || fail "empty"

# Log events: counts only; picked findings feed /rule; status stays "PR open".
bash "$S/log.sh" pr_opened MTP-1 '{"url":"u","repo":"fe"}'
bash "$S/log.sh" pr_review MTP-1 '{"findings":3,"blocker":1,"should_fix":1,"nit":1}' && pass "log: pr_review counts" || fail "pr_review"
{ bash "$S/log.sh" pr_review MTP-1 '{"findings":3,"blocker":1,"should_fix":1,"nit":1,"text":"secret"}' 2>&1 || true; } | grep -q "counts only" && pass "log: pr_review refuses text" || fail "pr_review text"
bash "$S/log.sh" pr_review_selected MTP-1 '{"selected":2,"total":3}' && pass "log: pr_review_selected" || fail "selected"
bash "$S/log.sh" correction MTP-1 '{"stage":"pr-review","text":"null check on empty list"}' && pass "log: pr-review correction" || fail "pr-review correction"
[ "$(jq -r .status "$T/state/tickets/MTP-1.json")" = pr-open ] && pass "fixing picked findings keeps status pr-open (no run limit)" || fail "status: $(jq -r .status "$T/state/tickets/MTP-1.json")"
[ "$(bash "$S/corrections.sh" pending | jq -r '.[] | select(.stage == "pr-review") | .text')" = "null check on empty list" ] && pass "/rule sees picked findings" || fail "corrections"

# Stop hook: waiting-pr-review notifies and sets the status the watcher skips.
printf '%s' '{"last_assistant_message":"findings...\nStatus: waiting-pr-review MTP-1 3 findings (1 blockers)"}' \
  | WF_DRY_RUN=1 WF_DRY_RUN_RECORD=1 bash "$S/notify.sh" stop > "$T/notify-out" 2>&1
grep -q "MTP-1 waiting" "$T/notify-out" && pass "notify: waiting-pr-review sent" || fail "notify: $(cat "$T/notify-out")"
[ "$(jq -r .status "$T/state/tickets/MTP-1.json")" = waiting-pr-review ] && pass "status waiting-pr-review" || fail "status after stop"
grep -q 'pr-open|waiting-pr-review|done) ;;' "$S/watch.sh" && pass "watcher: a session waiting on PR review takes no slot" || fail "watch slot"

# The reviewer agent: read-only tools, never posts.
A="$here/../agents/ticket-pr-reviewer.md"
grep -qx "tools: Read, Grep, Glob" "$A" && pass "reviewer agent: Read/Grep/Glob only (no Bash, can't reach GitHub)" || fail "agent tools"
grep -q "^name: ticket-pr-reviewer$" "$A" && grep -q 'subagent_type: "ticket-pr-reviewer"' "$here/../skills/ticket/SKILL.md" && pass "SKILL.md launches the installed agent by name" || fail "agent name"

[ "$fails" -eq 0 ] && echo "pr_review_test: all passed" || { echo "pr_review_test: $fails failed"; exit 1; }

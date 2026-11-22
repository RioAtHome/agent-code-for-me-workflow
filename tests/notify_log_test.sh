#!/usr/bin/env bash
# Phase 1: notify.sh events/methods/dedupe/hooks, log.sh, report.sh, and the
# watcher's pr_outcome recording. Stubs: curl (Slack), gh, pending.sh.
set -euo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
T="$(mktemp -d)"
trap 'rm -rf "$T"' EXIT
fails=0
pass() { echo "ok   $*"; }
fail() { echo "FAIL $*"; fails=$((fails + 1)); }

mkdir -p "$T/skill/scripts" "$T/bin"
cp "$here/../skills/ticket/scripts/"*.sh "$T/skill/scripts/"
cp "$here/stub_resolve.sh" "$T/skill/scripts/resolve-base.sh"
printf '#!/usr/bin/env bash\necho "[]"\n' > "$T/skill/scripts/pending.sh"
chmod +x "$T/skill/scripts/"*.sh
echo '{ "notify": { "methods": ["slack-dm", "os"] }, "repos": {} }' > "$T/skill/config.json"
export WF_STATE_DIR="$T/state" WF_ENV_FILE="$T/none.env" WF_DRY_RUN=1 WF_DRY_RUN_RECORD=1 PATH="$T/bin:$PATH"
S="$T/skill/scripts"
N="$S/notify.sh"

# --- events and methods
out="$(SLACK_USER_TOKEN=xoxp-x bash "$N" waiting-plan MTP-1 "plan ready for approval")"
echo "$out" | grep -qx "slack-dm: MTP-1 waiting: plan ready for approval" && echo "$out" | grep -qx "title: MTP-1 waiting" \
  && pass "event goes to slack-dm and os" || fail "methods: $out"
out="$(SLACK_USER_TOKEN=xoxp-x bash "$N" waiting-plan MTP-1 "plan ready for approval")"
[ -z "$out" ] && pass "same event twice in a row: sent once" || fail "dedupe: $out"
for e in waiting-review question blocked pr-opened; do
  out="$(bash "$N" "$e" MTP-1 "msg $e")"
  echo "$out" | grep -q "body: msg $e" || fail "event $e: $out"
done
pass "all five events deliver"
out="$(bash "$N" waiting-plan MTP-1 "plan ready for approval")"
[ -n "$out" ] && pass "same event again after a different one: sent" || fail "dedupe reset"
out="$(bash "$N" waiting-plan MTP-1 "x")"; echo "$out" | grep -q slack-dm && fail "slack-dm without token" || pass "no Slack token: slack-dm skipped"
bash "$N" bogus MTP-1 "x" 2>&1 | grep -q "unknown event" && pass "unknown event reported, exit 0" || fail "unknown event"

# --- Slack failure never breaks the caller (real code path, stubbed curl)
printf '#!/usr/bin/env bash\ncat >/dev/null\necho %s\n' "'{\"ok\":false,\"error\":\"invalid_auth\"}'" > "$T/bin/curl"; chmod +x "$T/bin/curl"
if out="$(WF_DRY_RUN='' SLACK_USER_TOKEN=xoxp-bad bash "$N" blocked MTP-2 "x" 2>&1)"; then
  grep -q "slack-dm failed: .*invalid_auth" "$T/state/notify.log" && pass "Slack failure: run continues, logged" || fail "slack failure log: $out"
else fail "Slack failure failed the caller"; fi

# --- hooks
hook() { jq -n --arg m "$1" '{last_assistant_message: $m}' | bash "$N" stop; }
out="$(hook $'## Plan\n...\n**Status:** waiting-review MTP-3 changes ready for review')"
echo "$out" | grep -qx "title: MTP-3 waiting" && echo "$out" | grep -qx "body: changes ready for review" && pass "Stop hook: structured status line" || fail "hook: $out"
out="$(hook $'Which ticket?\nnothing structured')"
echo "$out" | grep -qx "body: Which ticket?" && pass "Stop hook: unstructured message still notifies" || fail "hook fallback: $out"
out="$(echo '{"message":"Claude needs your permission to use Bash"}' | bash "$N" notification)"
echo "$out" | grep -q "permission to use Bash" && pass "Notification hook" || fail "notification hook: $out"

# --- log.sh
L="$S/log.sh"
bash "$L" started MTP-5 '{"repos":["fe"],"base":"MTP-10741","resumed":false}'
bash "$L" plan_posted MTP-5
bash "$L" question MTP-5 '{"text":"RTL variant?"}'
bash "$L" correction MTP-5 '{"stage":"plan","text":"use the existing Callout tokens, not new colours"}'
bash "$L" plan_approved MTP-5
bash "$L" verify_round MTP-5 '{"round":1,"result":"fail","failed":"npm run format:check"}'
bash "$L" verify_round MTP-5 '{"round":2,"result":"pass","failed":null}'
bash "$L" correction MTP-5 '{"stage":"review","text":"rename prop tone to variant"}'
bash "$L" pr_opened MTP-5 '{"url":"https://github.com/o/r/pull/9","repo":"fe"}'
bash "$L" finished MTP-5 '{"outcome":"pr-opened"}'
R="$T/state/runs.jsonl"
[ "$(wc -l < "$R" | tr -d ' ')" = 10 ] && pass "log appends one line per event" || fail "log lines: $(wc -l < "$R")"
[ "$(jq -rs '[.[] | select(.event == "correction") | .text] | join(" | ")' "$R")" = "use the existing Callout tokens, not new colours | rename prop tone to variant" ] \
  && pass "correction text kept verbatim, both stages" || fail "corrections"
jq -e 'all(.ts and .ticket == "MTP-5")' -s "$R" >/dev/null && pass "every event has ticket and ts" || fail "ts/ticket"
{ bash "$L" correction MTP-5 '{"stage":"plan"}' 2>&1 || true; } | grep -q "correction needs" && pass "correction without text rejected" || fail "correction validation"
{ bash "$L" nope MTP-5 2>&1 || true; } | grep -q "unknown event" && pass "unknown log event rejected" || fail "log event validation"

# --- report.sh
bash "$L" started MTP-6 '{"repos":["be"],"base":"main","resumed":false}'
out="$(bash "$S/report.sh")"
echo "$out" | grep -E '^MTP-5 +implement +- +[0-9]+m +2 +1 +2 +1 +pr-opened' >/dev/null && pass "report: line for MTP-5" || fail "report MTP-5: $out"
echo "$out" | grep -E '^MTP-6 .* running' >/dev/null && pass "report: unfinished ticket shows running" || fail "report MTP-6: $out"

# --- report: tokens from Claude Code transcripts of sessions named "ticket <KEY>"
P="$T/projects/$(printf '%s' "$HOME/.manara-worktrees" | sed 's#[/.]#-#g')"
mkdir -p "$P"
{ echo '{"type":"custom-title","customTitle":"ticket MTP-5"}'
  echo '{"type":"assistant","message":{"model":"claude-sonnet-5-5","usage":{"input_tokens":10,"cache_creation_input_tokens":1000,"cache_read_input_tokens":2000000,"output_tokens":5000}}}'
  echo '{"type":"assistant","message":{"model":"claude-sonnet-5-5","usage":{"input_tokens":10,"cache_creation_input_tokens":0,"cache_read_input_tokens":1000000,"output_tokens":3000}}}'
} > "$P/s1.jsonl"
echo '{"type":"custom-title","customTitle":"something else"}' > "$P/s2.jsonl"
out="$(CLAUDE_PROJECTS_DIR="$T/projects" bash "$S/report.sh" MTP-5)"
echo "$out" | grep -E '^MTP-5 .* 2 +3M +3M +8k +sonnet-5-5$' >/dev/null && pass "report: turns, tokens, cache reads, output, model" || fail "report tokens: $out"

# --- watcher records pr_outcome once per state change
cat > "$T/bin/gh" <<EOF
#!/usr/bin/env bash
case "\$1 \$2" in
  "pr view") echo "{\"state\":\"\$(cat "$T/prstate")\",\"reviewDecision\":\"\$(cat "$T/prreview" 2>/dev/null)\"}" ;;
  "api repos/o/r/pulls/9/comments") echo 4 ;;
  *) echo '[]' ;;
esac
EOF
chmod +x "$T/bin/gh"
echo OPEN > "$T/prstate"; echo CHANGES_REQUESTED > "$T/prreview"
bash "$S/watch.sh" --once >/dev/null 2>&1
bash "$S/watch.sh" --once >/dev/null 2>&1
[ "$(jq -s '[.[] | select(.event == "pr_outcome" and .outcome == "changes-requested")] | length' "$R")" = 1 ] \
  && pass "changes-requested logged once across passes" || fail "changes-requested: $(grep pr_outcome "$R")"
echo MERGED > "$T/prstate"
bash "$S/watch.sh" --once >/dev/null 2>&1
bash "$S/watch.sh" --once >/dev/null 2>&1
[ "$(jq -sc '[.[] | select(.event == "pr_outcome") | [.outcome, .review_comments]]' "$R")" = '[["changes-requested",4],["merged",4]]' ] \
  && pass "merge adds pr_outcome on the next pass, once" || fail "merged: $(grep pr_outcome "$R")"
bash "$S/report.sh" MTP-5 | grep -q "merged" && pass "report shows PR outcome" || fail "report outcome"

[ "$fails" -eq 0 ] && echo "notify_log_test: all passed" || { echo "notify_log_test: $fails failed"; exit 1; }

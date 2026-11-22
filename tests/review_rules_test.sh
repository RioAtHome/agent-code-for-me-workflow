#!/usr/bin/env bash
# Tests `ticket review` (per-ticket VS Code workspace + diffs, safe for two
# tickets at once) and corrections.sh (pending / mark for /rule --from-log).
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
chmod +x "$T/skill/scripts/"*.sh
S="$T/skill/scripts"
for r in manara-frontend manara-backend; do
  g init -q --bare "$T/$r.git"; g clone -q "$T/$r.git" "$T/$r" 2>/dev/null
  (cd "$T/$r" && g commit -q --allow-empty -m init && g push -q origin HEAD:EPIC-1 2>/dev/null && g fetch -q)
done
cat > "$T/config.json" <<EOF
{ "worktreeRoot": "$T/wt", "branchPattern": "{ticketKey}",
  "repos": { "fe": { "path": "$T/manara-frontend" }, "be": { "path": "$T/manara-backend" } } }
EOF
# VS Code stub: one line per invocation with all its arguments.
printf '#!/usr/bin/env bash\necho "$*" >> "%s/code-calls"\n' "$T" > "$T/bin/code"; chmod +x "$T/bin/code"
export WF_CONFIG="$T/config.json" WF_ENV_FILE="$T/none.env" WF_STATE_DIR="$T/state" WF_CODE="$T/bin/code"

# Two tickets, each with work: one committed, one also uncommitted + untracked.
bash "$S/branch.sh" MTP-1 fe >/dev/null 2>&1
bash "$S/branch.sh" MTP-2 fe be >/dev/null 2>&1
(cd "$T/wt/MTP-1/manara-frontend" && echo one > a.txt && g add a.txt && g commit -q -m "one")
(cd "$T/wt/MTP-2/manara-frontend" && echo two > b.txt && g add b.txt && g commit -q -m "two" && echo wip >> b.txt && echo new > untracked.txt)

out1="$(bash "$S/cli.sh" review MTP-1)"
out2="$(bash "$S/cli.sh" review MTP-2)"
echo "$out1" | grep -q "one" && echo "$out1" | grep -q "a.txt" && pass "review prints commits and files" || fail "summary: $out1"
echo "$out2" | grep -q "untracked files, not in the diff" && pass "untracked files called out" || fail "untracked: $out2"
grep -q "+wip" "$T/state/review/MTP-2/manara-frontend.diff" && pass "diff includes uncommitted changes" || fail "uncommitted diff"
! grep -q "a.txt" "$T/state/review/MTP-2/manara-frontend.diff" && ! grep -q "b.txt" "$T/state/review/MTP-1/manara-frontend.diff" \
  && pass "each ticket's diff has only its own work" || fail "diffs mixed"

ws1="$T/state/review/MTP-1/MTP-1.code-workspace"; ws2="$T/state/review/MTP-2/MTP-2.code-workspace"
[ "$(jq -r '[.folders[].path] | join(",")' "$ws1")" = "$T/wt/MTP-1/manara-frontend" ] \
  && pass "workspace holds only the ticket's real worktrees (no sibling links to your checkouts)" || fail "ws1: $(cat "$ws1")"
[ "$(jq -r '[.folders[].path] | sort | join(",")' "$ws2")" = "$T/wt/MTP-2/manara-backend,$T/wt/MTP-2/manara-frontend" ] && pass "multi-repo ticket: both worktrees" || fail "ws2"
jq -r '.settings["window.title"]' "$ws1" | grep -q "^MTP-1 review" && pass "window titled with the ticket" || fail "title"
[ "$(grep -c -- '^-n ' "$T/code-calls")" = 2 ] && grep -q "^-n $ws1 " "$T/code-calls" && grep -q "^-n $ws2 " "$T/code-calls" \
  && pass "two tickets: two separate new windows" || fail "windows: $(cat "$T/code-calls")"

bash "$S/worktree.sh" remove MTP-1 >/dev/null 2>&1 || true
(cd "$T/wt/MTP-1/manara-frontend" 2>/dev/null && g push -q -u origin MTP-1 2>/dev/null) || true
bash "$S/worktree.sh" remove MTP-1 >/dev/null 2>&1 || true
{ bash "$S/cli.sh" review MTP-1 2>&1 || true; } | grep -q "has no worktrees" && pass "no worktrees: says to check the branch out" || fail "no worktrees"

# corrections.sh
mkdir -p "$T/state"
{ echo '{"ts":"2026-11-15T01:00:00Z","event":"correction","ticket":"MTP-1","stage":"plan","text":"reuse react-slick"}'
  echo '{"ts":"2026-11-15T02:00:00Z","event":"question","ticket":"MTP-1","text":"q"}'
  echo '{"ts":"2026-11-15T03:00:00Z","event":"correction","ticket":"MTP-2","stage":"review","text":"write tests"}'
} > "$T/state/runs.jsonl"
C="$S/corrections.sh"
[ "$(bash "$C" pending | jq -c '[.[].id]')" = '["MTP-1@2026-11-15T01:00:00Z","MTP-2@2026-11-15T03:00:00Z"]' ] && pass "pending lists corrections only, with ids" || fail "pending: $(bash "$C" pending)"
bash "$C" mark "MTP-1@2026-11-15T01:00:00Z"
bash "$C" mark "MTP-1@2026-11-15T01:00:00Z"
[ "$(bash "$C" pending | jq -c '[.[].ticket]')" = '["MTP-2"]' ] && [ "$(wc -l < "$T/state/corrections-reviewed" | tr -d ' ')" = 1 ] \
  && pass "marked corrections are never proposed again" || fail "mark"
{ bash "$C" mark "nonsense" 2>&1 || true; } | grep -q "not a correction id" && pass "bad id rejected" || fail "bad id"

[ "$fails" -eq 0 ] && echo "review_rules_test: all passed" || { echo "review_rules_test: $fails failed"; exit 1; }

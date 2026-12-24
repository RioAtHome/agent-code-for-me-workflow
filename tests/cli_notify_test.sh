#!/usr/bin/env bash
# Tests cli.sh (stubbed claude) and notify.sh (dry run).
set -euo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
T="$(mktemp -d)"
trap 'rm -rf "$T"' EXIT
fails=0
pass() { echo "ok   $*"; }
fail() { echo "FAIL $*"; fails=$((fails + 1)); }

mkdir -p "$T/skill/scripts" "$T/bin"
cp "$here/../skills/ticket/scripts/"*.sh "$T/skill/scripts/"
for r in be fe; do git init -q "$T/$r"; done
cat > "$T/skill/config.json" <<J
{ "defaultRepos": ["fe"], "worktreeRoot": "$T/wt",
  "repos": { "be": { "path": "$T/be" }, "fe": { "path": "$T/fe" }, "gone": { "path": "$T/nope" } } }
J
# claude stub: records cwd and args, one per line.
cat > "$T/bin/claude" <<S
#!/usr/bin/env bash
{ echo "cwd=\$PWD"; for a in "\$@"; do echo "arg=\$a"; done; } > "$T/claude.log"
S
chmod +x "$T/bin/claude"
export PATH="$T/bin:$PATH" WF_ENV_FILE="$T/none.env" WF_STATE_DIR="$T/state"
CLI="$T/skill/scripts/cli.sh"
log() { cat "$T/claude.log"; }

bash "$CLI" MTP-5 --base MTP-10900 --repos be,fe
log | grep -qx "cwd=$T/wt" && pass "cli: starts in the worktree root" || fail "cwd: $(log | head -1)"
log | grep -qx "arg=ticket MTP-5" && pass "cli: session named 'ticket MTP-5'" || fail "name: $(log)"
log | grep -qx "arg=/ticket MTP-5 --base MTP-10900 --repos be,fe" && pass "cli: args passed to /ticket" || fail "prompt: $(log)"
settings() { log | grep -A1 -x "arg=--settings" | tail -1 | sed 's/^arg=//'; }
dirs() { settings | jq -r '.permissions.additionalDirectories[]'; }
log | grep -qx "arg=--add-dir" && fail "cli: --add-dir used (asks to trust each dir every session)" || pass "cli: no --add-dir"
dirs | grep -qx "$T/be" && dirs | grep -qx "$T/fe" && pass "cli: main checkouts in additionalDirectories" || fail "dirs: $(settings)"
log | grep -q "nope" && fail "cli: missing repo added" || pass "cli: missing repo skipped"
dirs | grep -qx "$T/skill" && pass "cli: skill dir added (for /rule)" || fail "skill dir"
settings | jq -r '.hooks.SessionEnd[0].hooks[0].command' | grep -q "cleanup.sh' session-end$" && pass "cli: SessionEnd hook runs cleanup.sh session-end" || fail "SessionEnd hook: $(settings)"
[ "$(settings | jq -c .attribution)" = '{"commit":"","pr":""}' ] && pass "cli: commit/PR attribution turned off" || fail "attribution settings: $(settings)"

[ -s "$T/state/locks/MTP-5/pid" ] && pass "cli: per-ticket session lock taken" || fail "lock: $(ls -R "$T/state")"
# A live session already holds MTP-5: a second one is refused.
sleep 30 & echo $! > "$T/state/locks/MTP-5/pid"
{ bash "$CLI" MTP-5 2>&1 || true; } | grep -q "already has a running session" && pass "cli: duplicate session refused" || fail "duplicate"
kill %1 2>/dev/null || true

# Model/effort: config defaults, overridden per run, never passed to /ticket.
jq '.session = {model: "claude-sonnet-5-5", effort: "medium"}' "$T/skill/config.json" > "$T/c" && mv "$T/c" "$T/skill/config.json"
rm -rf "$T/state/locks"
bash "$CLI" MTP-6
log | grep -A1 -x "arg=--model" | grep -qx "arg=claude-sonnet-5-5" && log | grep -A1 -x "arg=--effort" | grep -qx "arg=medium" \
  && pass "cli: model and effort from config" || fail "session config: $(log)"
rm -rf "$T/state/locks"
bash "$CLI" MTP-6 --model opus --effort high --repos fe
log | grep -A1 -x "arg=--model" | grep -qx "arg=opus" && log | grep -A1 -x "arg=--effort" | grep -qx "arg=high" \
  && log | grep -qx "arg=/ticket MTP-6 --repos fe" && pass "cli: --model/--effort override, not passed to /ticket" || fail "override: $(log)"
{ bash "$CLI" MTP-6 --model 2>&1 || true; } | grep -q "needs a value" && pass "cli: --model without value rejected" || fail "model no value"
rm -rf "$T/state/locks"

bash "$CLI" --base MTP-10900
log | grep -qx "arg=ticket" && pass "cli: --base value not taken as the key" || fail "base as key: $(log)"

bash "$CLI" resume MTP-5
log | grep -qx "cwd=$T/wt" && log | grep -qx "arg=--resume" && log | grep -qx "arg=ticket MTP-5" && pass "cli: resume by name from the same dir" || fail "resume: $(log)"

n_before="$(ls "$T/state/locks" | wc -l)"
bash "$CLI" rule "don't use any"
[ "$(ls "$T/state/locks" | wc -l)" = "$n_before" ] && pass "cli: rule sessions take no lock" || fail "rule took lock"
log | grep -qx "arg=/rule don't use any" && pass "cli: rule" || fail "rule: $(log)"

{ bash "$CLI" --bogus 2>&1 || true; } | grep -q "unknown option" && pass "cli: unknown option rejected" || fail "bogus"

# notify.sh is covered by notify_log_test.sh.

[ "$fails" -eq 0 ] && echo "cli_notify_test: all passed" || { echo "cli_notify_test: $fails failed"; exit 1; }

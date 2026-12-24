#!/usr/bin/env bash
# Tests proc.sh (recorded background processes), cleanup.sh (end of a run)
# and the SessionEnd hook. worktree.sh remove is stubbed: branch_test covers it.
set -euo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
T="$(mktemp -d)"
fails=0
pass() { echo "ok   $*"; }
fail() { echo "FAIL $*"; fails=$((fails + 1)); }

mkdir -p "$T/skill/scripts"
cp "$here/../skills/ticket/scripts/"*.sh "$T/skill/scripts/"
cat > "$T/skill/scripts/worktree.sh" <<EOF
#!/usr/bin/env bash
echo "\$*" >> "$T/worktree-calls"
[ ! -e "$T/refuse" ] || { echo "MTP-1: keeping worktrees: fe: 1 unpushed commit(s);" >&2; exit 1; }
EOF
chmod +x "$T/skill/scripts/"*.sh
S="$T/skill/scripts"
cat > "$T/config.json" <<EOF
{ "worktreeRoot": "$T/wt", "repos": {}, "worktree": { "cleanup": "after-pr" } }
EOF
export WF_CONFIG="$T/config.json" WF_ENV_FILE="$T/none.env" WF_STATE_DIR="$T/state" WF_STOP_WAIT=2
trap 'for p in $(jq -r ".procs // {} | .[].pid" "$T"/state/tickets/*.json 2>/dev/null); do kill -9 -- "-$p" "$p" 2>/dev/null; done; rm -rf "$T"' EXIT

alive() { kill -0 "$1" 2>/dev/null; }
state() { jq -c "$2" "$T/state/tickets/$1.json"; }

# proc.sh start: detached, own process group, output in the ticket's temp folder.
out="$(cd "$T" && "$S/proc.sh" start MTP-1 dev 'echo hello; sleep 60 & sleep 60')"
pid="$(state MTP-1 '.procs.dev.pid')"
sleep 0.3
child="$(pgrep -g "$pid" | grep -vx "$pid" | head -1)"
grep -q "hello" "$T/wt/_tmp/MTP-1/dev.log" && printf '%s' "$out" | grep -q "log $T/wt/_tmp/MTP-1/dev.log" \
  && pass "start: recorded, output in the ticket's temp folder" || fail "start: $out"
[ -n "$child" ] && alive "$child" && pass "start: command runs in its own process group" || fail "no child in group $pid"
{ "$S/proc.sh" start MTP-1 dev 'sleep 1' 2>&1 || true; } | grep -q "already running" && pass "start: refuses a name that is running" || fail "duplicate start"
"$S/proc.sh" list MTP-1 | jq -e '.[] | select(.name == "dev") | .alive' >/dev/null && pass "list: alive" || fail "list"

# proc.sh stop: the whole group, and the record goes.
"$S/proc.sh" stop MTP-1 dev | grep -q "dev: stopped" && ! alive "$pid" && ! alive "$child" \
  && [ "$(state MTP-1 '.procs.dev')" = null ] && pass "stop: group stopped (children too), record removed" || fail "stop"

# A pid whose start time doesn't match the record is someone else's: left alone.
other="$(sleep 60 >/dev/null 2>&1 & echo $!)"   # not a job of this shell: no "Terminated" noise
"$S/proc.sh" register MTP-1 other "$other"
jq '.procs.other.lstart = "Mon Jan  1 00:00:00 2001"' "$T/state/tickets/MTP-1.json" > "$T/s" && mv "$T/s" "$T/state/tickets/MTP-1.json"
"$S/proc.sh" stop MTP-1 | grep -q "other: pid reused, left alone" && alive "$other" && pass "stop: reused pid left alone" || fail "reused pid"
kill "$other"

# register / unregister (what ci.sh does for itself).
reg="$(sleep 60 >/dev/null 2>&1 & echo $!)"
"$S/proc.sh" register MTP-1 ci-fe "$reg"
"$S/proc.sh" unregister MTP-1 ci-fe
[ "$(state MTP-1 '.procs["ci-fe"]')" = null ] && alive "$reg" && pass "unregister: record gone, process untouched" || fail "unregister"
"$S/proc.sh" register MTP-1 ci-fe "$reg"
"$S/proc.sh" stop MTP-1 >/dev/null; ! alive "$reg" && pass "stop: registered (non-group) process stopped" || fail "stop registered"

# cleanup.sh pr-opened: processes, temp folder, worktrees, finished logged.
(cd "$T" && "$S/proc.sh" start MTP-1 dev 'sleep 60' >/dev/null)
pid="$(state MTP-1 '.procs.dev.pid')"
echo body > "$T/wt/_tmp/MTP-1/pr-body.md"
"$S/cleanup.sh" MTP-1 pr-opened >/dev/null
! alive "$pid" && [ ! -e "$T/wt/_tmp/MTP-1" ] && grep -qx "remove MTP-1" "$T/worktree-calls" \
  && tail -1 "$T/state/runs.jsonl" | jq -e '.event == "finished" and .outcome == "pr-opened"' >/dev/null \
  && pass "cleanup pr-opened: processes stopped, temp deleted, worktrees removed, finished logged" || fail "cleanup pr-opened"

# Worktrees kept (unpushed work): exit 1 with the reason, still logged.
rm -f "$T/worktree-calls"; touch "$T/refuse"
if out="$("$S/cleanup.sh" MTP-1 pr-opened 2>&1)"; then fail "kept worktrees should exit 1"; else
  printf '%s' "$out" | grep -q "unpushed" && tail -1 "$T/state/runs.jsonl" | jq -e '.event == "finished"' >/dev/null \
    && pass "cleanup: kept worktrees exit 1 with the reason, finished still logged" || fail "kept: $out"
fi
rm -f "$T/refuse"

# blocked / abandoned: worktrees kept, no remove.
rm -f "$T/worktree-calls"
"$S/cleanup.sh" MTP-1 blocked >/dev/null && [ ! -e "$T/worktree-calls" ] \
  && [ "$(state MTP-1 .status)" = '"blocked"' ] && pass "cleanup blocked: worktrees kept" || fail "blocked"
{ "$S/cleanup.sh" MTP-1 oops 2>&1 || true; } | grep -q "outcome must be" && pass "cleanup: unknown outcome refused" || fail "outcome check"

# after-merge: no remove at the end of the run.
jq '.worktree.cleanup = "after-merge"' "$T/config.json" > "$T/c" && mv "$T/c" "$T/config.json"
"$S/cleanup.sh" MTP-1 pr-opened | grep -q "after-merge" && [ ! -e "$T/worktree-calls" ] && pass "cleanup after-merge: worktrees kept" || fail "after-merge"

# SessionEnd hook: finds the ticket from the session lock (held by an ancestor:
# here this test's shell) and stops its processes; skipped on /clear.
mkdir -p "$T/state/locks/MTP-2" && echo $$ > "$T/state/locks/MTP-2/pid"
(cd "$T" && "$S/proc.sh" start MTP-2 dev 'sleep 60' >/dev/null)
pid="$(state MTP-2 '.procs.dev.pid')"
echo '{"reason":"clear"}' | "$S/cleanup.sh" session-end
alive "$pid" && [ -d "$T/wt/_tmp/MTP-2" ] && pass "session-end: nothing on /clear" || fail "clear"
echo '{"reason":"prompt_input_exit"}' | "$S/cleanup.sh" session-end
! alive "$pid" && [ ! -e "$T/wt/_tmp/MTP-2" ] && pass "session-end: processes stopped, temp deleted" || fail "session-end"
rm -rf "$T/state/locks/MTP-2"

# Session started without a key: log.sh started records it in the lock.
mkdir -p "$T/state/locks/session-1" && echo $$ > "$T/state/locks/session-1/pid"
"$S/log.sh" started MTP-3 '{"repos":["fe"],"base":"main"}'
(cd "$T" && "$S/proc.sh" start MTP-3 dev 'sleep 60' >/dev/null)
pid="$(state MTP-3 '.procs.dev.pid')"
echo '{}' | "$S/cleanup.sh" session-end
[ "$(cat "$T/state/locks/session-1/key")" = MTP-3 ] && ! alive "$pid" && pass "session-end: keyless session uses the key log.sh recorded" || fail "keyless"
rm -rf "$T/state/locks/session-1"
echo '{}' | "$S/cleanup.sh" session-end && pass "session-end: no session lock, no error" || fail "no lock"

# worktree.sh tmp (the real one).
[ "$(bash "$here/../skills/ticket/scripts/worktree.sh" tmp MTP-9)" = "$T/wt/_tmp/MTP-9" ] && [ -d "$T/wt/_tmp/MTP-9" ] \
  && pass "worktree.sh tmp: creates and prints the temp folder" || fail "tmp"

[ "$fails" -eq 0 ] && echo "cleanup_test: all passed" || { echo "cleanup_test: $fails failed"; exit 1; }

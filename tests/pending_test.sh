#!/usr/bin/env bash
# Tests pending.sh with a stubbed jira.sh and gh. No network.
set -euo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
T="$(mktemp -d)"
trap 'rm -rf "$T"' EXIT
fails=0
pass() { echo "ok   $*"; }
fail() { echo "FAIL $*"; fails=$((fails + 1)); }
g() { git -c user.email=t@t -c user.name=t "$@"; }

# Copy scripts, replace jira.sh with a stub.
mkdir -p "$T/skill/scripts" "$T/bin"
cp "$here/../skills/ticket/scripts/"*.sh "$T/skill/scripts/"
cat > "$T/skill/scripts/jira.sh" <<'EOF'
#!/usr/bin/env bash
cat <<'J'
[{"key":"MTP-1","summary":"new one","type":"Task","parent":null},
 {"key":"MTP-2","summary":"has local branch","type":"Task","parent":null},
 {"key":"MTP-3","summary":"has remote branch","type":"Task","parent":null},
 {"key":"MTP-4","summary":"merged PR in repo b","type":"Task","parent":null}]
J
EOF
# gh stub: MTP-4 has a (merged) PR in repo b only; MTP-3 exists on b's remote.
cat > "$T/bin/gh" <<'EOF'
#!/usr/bin/env bash
if [ "$1" = api ]; then
  case "$2" in */heads/MTP-3) [ "$(basename "$PWD")" = b ] && echo 1 || echo 0 ;; *) echo 0 ;; esac
  exit 0
fi
head=""; while [ $# -gt 0 ]; do [ "$1" = "--head" ] && head="$2"; shift; done
if [ "$head" = "MTP-4" ] && [ "$(basename "$PWD")" = "b" ]; then echo '[{"url":"https://x/pr/4"}]'; else echo '[]'; fi
EOF
chmod +x "$T/skill/scripts/"*.sh "$T/bin/gh"

for r in a b; do
  g init -q --bare "$T/$r.git"; g clone -q "$T/$r.git" "$T/$r" 2>/dev/null
  (cd "$T/$r" && g commit -q --allow-empty -m init && g push -q origin HEAD:main 2>/dev/null)
done
g -C "$T/a" branch MTP-2
g -C "$T/b" push -q origin HEAD:refs/heads/MTP-3 2>/dev/null
g -C "$T/a" branch MTP-4

cat > "$T/skill/config.json" <<EOF
{ "branchPattern": "{ticketKey}",
  "repos": { "a": { "path": "$T/a" }, "b": { "path": "$T/b" }, "gone": { "path": "$T/does-not-exist" } } }
EOF

out="$(PATH="$T/bin:$PATH" bash "$T/skill/scripts/pending.sh" 2>"$T/err")"
st() { jq -r --arg k "$1" '(.[] | select(.key == $k) | .state) // "absent"' <<<"$out"; }
[ "$(st MTP-1)" = new ] && pass "MTP-1 new" || fail "MTP-1: $(st MTP-1)"
[ "$(st MTP-2)" = branch-exists ] && pass "MTP-2 local branch -> branch-exists" || fail "MTP-2: $(st MTP-2)"
[ "$(st MTP-3)" = branch-exists ] && pass "MTP-3 remote branch -> branch-exists" || fail "MTP-3: $(st MTP-3)"
[ "$(st MTP-4)" = absent ] && pass "MTP-4 excluded (PR in another repo)" || fail "MTP-4: $(st MTP-4)"
grep -q "skipping gone" "$T/err" && pass "missing repo path skipped" || fail "missing repo not reported: $(cat "$T/err")"
[ "$(jq -r '.[0].summary' <<<"$out")" = "new one" ] && pass "ticket fields kept" || fail "fields"

[ "$fails" -eq 0 ] && echo "pending_test: all passed" || { echo "pending_test: $fails failed"; exit 1; }

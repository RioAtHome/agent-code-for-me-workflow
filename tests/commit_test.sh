#!/usr/bin/env bash
# Tests commit.sh: exact message from commitPattern, no trailers, refusals.
set -euo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
T="$(mktemp -d)"
trap 'rm -rf "$T"' EXIT
fails=0
pass() { echo "ok   $*"; }
fail() { echo "FAIL $*"; fails=$((fails + 1)); }

SUMMARY='Callout Message Component & "R&D" {x}'
mkdir -p "$T/skill/scripts"
cp "$here/../skills/ticket/scripts/"*.sh "$T/skill/scripts/"
cp "$here/stub_resolve.sh" "$T/skill/scripts/resolve-base.sh"
cat > "$T/skill/scripts/jira.sh" <<EOF
#!/usr/bin/env bash
jq -n --arg s '$SUMMARY' '{summary: \$s}'
EOF
chmod +x "$T/skill/scripts/"*.sh
git init -q "$T/a"
git -C "$T/a" config user.email t@t; git -C "$T/a" config user.name t
git -C "$T/a" commit -q --allow-empty -m init
mkdir -p "$T/wt/MTP-10778" && ln -s "$T/a" "$T/wt/MTP-10778/a"
cat > "$T/skill/config.json" <<EOF
{ "author": "Dev", "commitPattern": "{author}/[{ticketKey}]: {ticketSummary}",
  "worktreeRoot": "$T/wt", "repos": { "a": { "path": "$T/a" } } }
EOF
export WF_ENV_FILE="$T/none.env" WF_STATE_DIR="$T/state"
C="$T/skill/scripts/commit.sh"

{ bash "$C" MTP-10778 a 2>&1 || true; } | grep -q "expected ticket branch" && pass "refuses off the ticket branch" || fail "branch guard"
git -C "$T/a" checkout -q -b MTP-10778
{ bash "$C" MTP-10778 a 2>&1 || true; } | grep -q "nothing staged" && pass "refuses with nothing staged" || fail "nothing staged"

echo x > "$T/a/f"; git -C "$T/a" add f
out="$(bash "$C" MTP-10778 a)"
msg="$(git -C "$T/a" log -1 --format=%B)"
[ "$msg" = "Dev/[MTP-10778]: $SUMMARY" ] && pass "message is exactly the pattern: $msg" || fail "message: [$msg]"
git -C "$T/a" log -1 --format=%B | grep -qi "co-authored" && fail "trailer present" || pass "no trailers"
case "$out" in *"Dev/[MTP-10778]: "*) pass "prints hash and subject" ;; *) fail "output: $out" ;; esac

# No "author" in config: first word of git's user.name; none at all: a clear error.
jq 'del(.author)' "$T/skill/config.json" > "$T/c" && mv "$T/c" "$T/skill/config.json"
mkdir -p "$T/home"
echo y > "$T/a/g"; git -C "$T/a" add g
HOME="$T/home" GIT_CONFIG_NOSYSTEM=1 git config --global user.name "Sam Lee" && HOME="$T/home" git config --global user.email sam@example.com
HOME="$T/home" GIT_CONFIG_NOSYSTEM=1 bash "$C" MTP-10778 a >/dev/null
[ "$(git -C "$T/a" log -1 --format=%s)" = "Sam/[MTP-10778]: $SUMMARY" ] && pass "author falls back to git user.name's first word" || fail "author fallback: $(git -C "$T/a" log -1 --format=%s)"
rm -f "$T/home/.gitconfig"
echo z > "$T/a/h"; git -C "$T/a" add h
{ HOME="$T/home" GIT_CONFIG_NOSYSTEM=1 bash "$C" MTP-10778 a 2>&1 || true; } | grep -q 'set "author"' && pass "no author anywhere: clear error" || fail "missing author error"
git -C "$T/a" reset -q h

jq '.commitPattern = "{ticketKey}: {message}"' "$T/skill/config.json" > "$T/c" && mv "$T/c" "$T/skill/config.json"
echo y > "$T/a/f"; git -C "$T/a" add f
{ bash "$C" MTP-10778 a 2>&1 || true; } | grep -q "pass a message" && pass "{message} pattern needs a message" || fail "message required"
bash "$C" MTP-10778 a "Add callout" >/dev/null
[ "$(git -C "$T/a" log -1 --format=%B)" = "MTP-10778: Add callout" ] && pass "{message} pattern works" || fail "message pattern"

[ "$fails" -eq 0 ] && echo "commit_test: all passed" || { echo "commit_test: $fails failed"; exit 1; }

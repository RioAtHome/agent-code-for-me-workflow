#!/usr/bin/env bash
# Tests branch.sh / worktree.sh: per-ticket worktrees against throwaway repos
# with bare remotes. The developer's checkouts must never be touched.
set -euo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
T="$(mktemp -d)"
trap 'rm -rf "$T"' EXIT
fails=0
pass() { echo "ok   $*"; }
fail() { echo "FAIL $*"; fails=$((fails + 1)); }
g() { git -c user.email=t@t -c user.name=t "$@"; }

mkdir -p "$T/skill/scripts"
cp "$here/../skills/ticket/scripts/"*.sh "$T/skill/scripts/"
cp "$here/stub_resolve.sh" "$T/skill/scripts/resolve-base.sh"
chmod +x "$T/skill/scripts/"*.sh
S="$T/skill/scripts"

mkrepo() { # mkrepo <folder>: repo with main, EPIC-1 and EPIC-2 on its remote
  g init -q --bare "$T/$1.git"
  g clone -q "$T/$1.git" "$T/$1" 2>/dev/null
  (cd "$T/$1" && echo ".env" > .gitignore && g add .gitignore && g commit -q -m init && g branch -M main && g push -q origin main \
    && g checkout -q -b EPIC-1 && g commit -q --allow-empty -m epic && g push -q origin EPIC-1 \
    && g checkout -q -b EPIC-2 && g commit -q --allow-empty -m epic2 && g push -q origin EPIC-2 \
    && g checkout -q main)
}
mkrepo manara-frontend
mkrepo manara-backend
echo "SECRET=1" > "$T/manara-frontend/.env"

cat > "$T/config.json" <<EOF
{ "branchPattern": "{ticketKey}", "worktreeRoot": "$T/wt",
  "repos": {
    "fe": { "path": "$T/manara-frontend", "copyFiles": [".env", "missing.env"], "setup": ["echo run >> \"$T/setup-count\""] },
    "be": { "path": "$T/manara-backend" } } }
EOF
export WF_CONFIG="$T/config.json" WF_ENV_FILE="$T/none.env" WF_STATE_DIR="$T/state"
cur() { git -C "$1" symbolic-ref --short HEAD; }
W="$T/wt"

# The developer's own checkout: dirty and on another branch. It must stay exactly so.
(cd "$T/manara-frontend" && g checkout -q -b dev-work && echo wip > wip.txt)
snapshot() { (cd "$T/manara-frontend" && git status --porcelain && git symbolic-ref --short HEAD); }
before="$(snapshot)"

out="$(bash "$S/branch.sh" MTP-1 fe be 2>"$T/err")"
echo "$out" | grep -q "fe: worktree with new branch MTP-1 from origin/EPIC-1 at $W/MTP-1/manara-frontend" && pass "create from base, named after the repo folder" || fail "create: $out $(cat "$T/err")"
[ "$(git -C "$W/MTP-1/manara-frontend" rev-parse HEAD)" = "$(git -C "$T/manara-frontend" rev-parse origin/EPIC-1)" ] && pass "cut from origin/EPIC-1" || fail "wrong base"
[ "$(snapshot)" = "$before" ] && pass "The developer's dirty checkout on another branch: untouched" || fail "main checkout changed"
[ "$(cat "$W/MTP-1/manara-frontend/.env")" = "SECRET=1" ] && pass "copyFiles: .env copied" || fail "copyFiles"
grep -q "missing.env not found" "$T/err" && pass "copyFiles: missing file reported, not fatal" || fail "missing copyFile"
[ -z "$(git -C "$W/MTP-1/manara-frontend" status --porcelain)" ] && pass "worktree clean after copy (ignored files)" || fail "worktree dirty"

out="$(bash "$S/branch.sh" MTP-1 fe be 2>/dev/null)"
echo "$out" | grep -q "fe: worktree exists" && [ "$(wc -l < "$T/setup-count" | tr -d ' ')" = 1 ] && pass "rerun is a no-op; setup ran once" || fail "rerun: $out / $(cat "$T/setup-count")"

# A second ticket at the same time, on another base, in the same repos.
WF_BASE=EPIC-2 bash "$S/branch.sh" MTP-2 fe >/dev/null 2>&1
[ "$(cur "$W/MTP-2/manara-frontend")" = MTP-2 ] && [ "$(cur "$W/MTP-1/manara-frontend")" = MTP-1 ] && pass "two tickets side by side" || fail "parallel"
echo change > "$W/MTP-2/manara-frontend/x"
[ -z "$(git -C "$W/MTP-1/manara-frontend" status --porcelain)" ] && pass "work in one ticket doesn't leak into the other" || fail "leak"
rm "$W/MTP-2/manara-frontend/x"

# Existing remote-only branch: tracked.
(cd "$T/manara-backend" && g push -q origin origin/EPIC-1:refs/heads/MTP-3 2>/dev/null && g fetch -q)
out="$(bash "$S/branch.sh" MTP-3 be 2>/dev/null)"
echo "$out" | grep -q "be: worktree tracking origin/MTP-3" && pass "existing remote branch tracked" || fail "remote: $out"

# Branch checked out in the developer's checkout: clear refusal; once switched away, used.
(cd "$T/manara-backend" && g checkout -q -b MTP-4 origin/EPIC-1)
{ bash "$S/branch.sh" MTP-4 be 2>&1 || true; } | grep -q "checked out at .*/manara-backend; switch" && pass "branch checked out elsewhere: refused clearly" || fail "checked-out branch"
(cd "$T/manara-backend" && g checkout -q main)
out="$(bash "$S/branch.sh" MTP-4 be 2>/dev/null)"
echo "$out" | grep -q "worktree on existing branch MTP-4" && pass "existing local branch used" || fail "local: $out"

# Base missing in one repo: nothing is created anywhere.
(cd "$T/manara-backend" && g push -q origin --delete EPIC-2 2>/dev/null)
if out="$(WF_BASE=EPIC-2 bash "$S/branch.sh" MTP-5 fe be 2>&1)"; then fail "missing base should fail"; else
  case "$out" in *"MTP-5: base EPIC-2 not found in manara-backend"*) pass "missing base names repo and branch" ;; *) fail "msg: $out" ;; esac
fi
[ ! -e "$W/MTP-5" ] && pass "missing base: no worktree created" || fail "worktree created despite missing base"

# path / list
[ "$(bash "$S/worktree.sh" path MTP-1 fe)" = "$W/MTP-1/manara-frontend" ] && pass "path" || fail "path"
[ "$(bash "$S/worktree.sh" list | jq -r '[.[] | "\(.ticket)/\(.repo)"] | sort | join(",")')" = "MTP-1/be,MTP-1/fe,MTP-2/fe,MTP-3/be,MTP-4/be" ] && pass "list" || fail "list: $(bash "$S/worktree.sh" list)"

# Sibling links: untouched repos point at the main checkouts; a later
# worktree for that repo replaces the link.
[ -L "$W/MTP-2/manara-backend" ] && [ "$(readlink "$W/MTP-2/manara-backend")" = "$T/manara-backend" ] && pass "untouched repo linked as a sibling" || fail "sibling link"
WF_BASE=EPIC-1 bash "$S/branch.sh" MTP-2 be >/dev/null 2>&1
[ ! -L "$W/MTP-2/manara-backend" ] && [ "$(cur "$W/MTP-2/manara-backend")" = MTP-2 ] && pass "adding a repo later replaces the link with a worktree" || fail "link replace"
before_be="$(cd "$T/manara-backend" && git status --porcelain && git symbolic-ref --short HEAD)"
bash "$S/worktree.sh" remove MTP-3 >/dev/null 2>&1
[ ! -e "$W/MTP-3" ] && [ -d "$T/manara-frontend/.git" ] && pass "remove deletes sibling links only, not the checkout behind them" || fail "remove with link"
[ "$(cd "$T/manara-backend" && git status --porcelain && git symbolic-ref --short HEAD)" = "$before_be" ] && pass "backend checkout untouched" || fail "be touched"

# remove: unpushed or dirty work is kept; clean and pushed is removed.
(cd "$W/MTP-1/manara-frontend" && echo a > a && g add a && g commit -q -m work)
{ bash "$S/worktree.sh" remove MTP-1 2>&1 || true; } | grep -q "manara-frontend: 1 unpushed commit" && [ -d "$W/MTP-1/manara-frontend" ] \
  && pass "unpushed work: worktree kept and reported" || fail "unpushed kept"
(cd "$W/MTP-1/manara-frontend" && g push -q -u origin MTP-1 2>/dev/null)
echo dirty > "$W/MTP-1/manara-backend/d"
{ bash "$S/worktree.sh" remove MTP-1 2>&1 || true; } | grep -q "manara-backend: uncommitted changes" && pass "uncommitted work: kept" || fail "dirty kept"
rm "$W/MTP-1/manara-backend/d"
mkdir -p "$W/_pr-review/MTP-1" "$W/_pr-review/MTP-2" && touch "$W/_pr-review/MTP-1/context.json"
bash "$S/worktree.sh" remove MTP-1 >/dev/null && [ ! -e "$W/MTP-1" ] && pass "clean and pushed: removed" || fail "remove"
[ ! -e "$W/_pr-review/MTP-1" ] && [ -d "$W/_pr-review/MTP-2" ] && pass "remove deletes the ticket's PR review files only" || fail "pr-review cleanup"
rm -rf "$W/_pr-review"
# Re-created later (e.g. for review changes): from the pushed branch, with setup again.
n0="$(wc -l < "$T/setup-count" | tr -d ' ')"
out="$(bash "$S/branch.sh" MTP-1 fe 2>/dev/null)"
echo "$out" | grep -q "fe: worktree on existing branch MTP-1" && [ "$(wc -l < "$T/setup-count" | tr -d ' ')" = $((n0 + 1)) ] \
  && pass "re-created after remove: same branch, setup runs again" || fail "recreate: $out / $(cat "$T/setup-count")"
[ "$(git -C "$W/MTP-1/manara-frontend" log -1 --format=%s)" = work ] && pass "re-created worktree has the pushed work" || fail "recreate content"
bash "$S/worktree.sh" remove MTP-1 >/dev/null
[ "$(snapshot)" = "$before" ] && pass "The developer's checkout still untouched at the end" || fail "main checkout changed at end"

{ bash "$S/branch.sh" MTP-1 zz 2>&1 || true; } | grep -q "known: fe be" && pass "unknown alias lists known" || fail "unknown alias"

[ "$fails" -eq 0 ] && echo "branch_test: all passed" || { echo "branch_test: $fails failed"; exit 1; }

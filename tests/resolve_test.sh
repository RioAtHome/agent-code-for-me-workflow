#!/usr/bin/env bash
# Tests resolve-base.sh against a stubbed Jira hierarchy (curl stub). No network.
set -euo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
T="$(mktemp -d)"
trap 'rm -rf "$T"' EXIT
fails=0
pass() { echo "ok   $*"; }
fail() { echo "FAIL $*"; fails=$((fails + 1)); }

mkdir -p "$T/bin" "$T/issues"
issue() { # issue <key> <type> <summary> [parent]
  jq -n --arg k "$1" --arg t "$2" --arg s "$3" --arg p "${4:-}" \
    '{key: $k, fields: ({summary: $s, issuetype: {name: $t}} + (if $p == "" then {} else {parent: {key: $p}} end))}' > "$T/issues/$1.json"
}
issue MTP-10788 Sub-task "Divider Component" MTP-10756
issue MTP-10756 Story "Reusable components" MTP-10741
issue MTP-10741 Epic "TOF - Engineering V1"
issue MTP-20 Story "Story under epic" MTP-10741
issue MTP-30 Task "Orphan"
issue MTP-40 Sub-task "Sub-task, no epic" MTP-41
issue MTP-41 Story "Story, no epic"
issue MTP-50 Story "Loop a" MTP-51
issue MTP-51 Story "Loop b" MTP-50
issue MTP-60 Story "Parent fails" MTP-61
# curl stub: serves $T/issues/<KEY>.json; MTP-61 (or a missing file) -> HTTP 500.
cat > "$T/bin/curl" <<EOF
#!/usr/bin/env bash
cat >/dev/null
for a in "\$@"; do case "\$a" in https://*) url="\$a" ;; esac; done
k="\$(printf '%s' "\$url" | sed -E 's#.*/issue/([A-Z0-9-]+).*#\\1#')"
if [ -f "$T/issues/\$k.json" ]; then cat "$T/issues/\$k.json"; printf '\n200'; else printf '{"errorMessages":["boom"]}\n500'; fi
EOF
chmod +x "$T/bin/curl"
git init -q "$T/a"
cat > "$T/config.json" <<EOF
{ "defaultBase": "main", "jira": { "site": "https://example.atlassian.net", "epicType": "Epic" },
  "branchPattern": "{ticketKey}", "repos": { "a": { "path": "$T/a" } } }
EOF
export PATH="$T/bin:$PATH" WF_CONFIG="$T/config.json" WF_ENV_FILE="$T/none.env" \
  JIRA_EMAIL=x JIRA_API_TOKEN=y WF_STATE_DIR="$T/state"
R="$here/../skills/ticket/scripts/resolve-base.sh"
summary() { jq -c '{base, source, chain: [.chain[].key]}' <<<"$1"; }

out="$(bash "$R" MTP-10788)"
[ "$(summary "$out")" = '{"base":"MTP-10741","source":"epic","chain":["MTP-10788","MTP-10756","MTP-10741"]}' ] \
  && pass "sub-task -> story -> epic: base MTP-10741, 3-item chain" || fail "10788: $(summary "$out")"
[ "$(jq -r '.chain[2].summary' <<<"$out")" = "TOF - Engineering V1" ] && pass "chain carries type and summary" || fail "chain fields"
[ "$(jq -r .base "$T/state/tickets/MTP-10788.json")" = MTP-10741 ] && pass "result stored per ticket" || fail "state not stored"

out="$(bash "$R" MTP-20)"
[ "$(summary "$out")" = '{"base":"MTP-10741","source":"epic","chain":["MTP-20","MTP-10741"]}' ] && pass "story directly under epic" || fail "20: $(summary "$out")"

out="$(bash "$R" MTP-30)"
[ "$(summary "$out")" = '{"base":"main","source":"default","chain":["MTP-30"]}' ] && pass "no parent -> main, default" || fail "30: $(summary "$out")"

out="$(bash "$R" MTP-40)"
[ "$(summary "$out")" = '{"base":"main","source":"default","chain":["MTP-40","MTP-41"]}' ] && pass "no epic in chain -> main, chain to last ancestor" || fail "40: $(summary "$out")"

out="$(WF_BASE=foo bash "$R" MTP-10788)"
[ "$(summary "$out")" = '{"base":"foo","source":"override","chain":["MTP-10788","MTP-10756","MTP-10741"]}' ] && pass "WF_BASE override, chain still walked" || fail "override: $(summary "$out")"

if out="$(bash "$R" MTP-60 2>&1)"; then fail "Jira error should fail, got: $out"; else
  case "$out" in *main*) fail "Jira error fell through to main" ;; *"HTTP 500"*) pass "Jira error fails, no fallback to main" ;; *) fail "error: $out" ;; esac
fi
if out="$(bash "$R" MTP-50 2>&1)"; then fail "loop should fail"; else
  case "$out" in *"deeper than 6"*) pass "cap at 6 levels" ;; *) fail "cap: $out" ;; esac
fi

# Stacked tickets: "is blocked by" a ticket whose branch has work that isn't
# in the Epic branch (the fallback base) nor in main. Real git remote; gh stub
# answers "branch exists" from that remote and "merged PRs" from fixtures.
g() { git -c user.email=t@t -c user.name=t "$@"; }
git init -q --bare "$T/st.git"; g clone -q "$T/st.git" "$T/st" 2>/dev/null
(cd "$T/st" && g commit -q --allow-empty -m init && g branch -M main && g push -q origin main \
  && g checkout -q -b MTP-10741 && g commit -q --allow-empty -m epic && g push -q origin MTP-10741) 2>/dev/null
newbranch() { # newbranch <name> <from> [commits]: push a branch with N commits of its own
  (cd "$T/st" && g checkout -q -B "$1" "origin/$2" 2>/dev/null || g checkout -q -B "$1" "$2"
   i=0; while [ "$i" -lt "${3:-1}" ]; do g commit -q --allow-empty -m "$1 work $i"; i=$((i + 1)); done
   g push -q -f origin "$1" 2>/dev/null; g fetch -q)
}
jq --arg st "$T/st" '.repos = {st: {path: $st}}' "$T/config.json" > "$T/c2" && mv "$T/c2" "$T/config.json"
mkdir -p "$T/gh"
{
  echo '#!/usr/bin/env bash'
  echo 'case "$1" in'
  echo "  api) b=\"\$(printf '%s' \"\$2\" | sed -E 's#.*/heads/##')\"; git ls-remote --exit-code --heads origin \"\$b\" >/dev/null 2>&1 && echo 1 || echo 0 ;;"
  echo "  pr) h=\"\"; while [ \$# -gt 0 ]; do [ \"\$1\" = --head ] && h=\"\$2\"; shift; done; cat \"$T/gh/\$h.merged-prs\" 2>/dev/null || echo '[]' ;;"
  echo 'esac'
} > "$T/bin/gh"
chmod +x "$T/bin/gh"
link() { jq -n --arg t "$1" --arg k "$2" --arg s "$3" '{type: {name: $t, inward: "is blocked by"}, inwardIssue: {key: $k, fields: {summary: $s}}}'; }
stacked_issue() { jq -n --arg k "$1" --argjson l "$2" '{key: $k, fields: {summary: "Stacked", issuetype: {name: "Story"}, parent: {key: "MTP-10741"}, issuelinks: $l}}' > "$T/issues/$1.json"; }
res() { bash "$R" "$1" | jq -r '.base + " " + .source'; }

stacked_issue MTP-80 "[$(link Blocks MTP-79 'TextInput base')]"
newbranch MTP-79 MTP-10741 2
out="$(bash "$R" MTP-80)"
[ "$(jq -c '{base, source, epic, on: .stacked_on.key, repos: .stacked_on.repos}' <<<"$out")" = '{"base":"MTP-79","source":"stacked","epic":"MTP-10741","on":"MTP-79","repos":["st"]}' ] \
  && pass "blocker has work not in the Epic branch: stacked, Epic still recorded" || fail "stacked: $out"

echo '[{"baseRefName":"MTP-78"}]' > "$T/gh/MTP-79.merged-prs"
[ "$(res MTP-80)" = "MTP-79 stacked" ] && pass "PR merged into some other branch: still stacked (not in the Epic)" || fail "merged elsewhere: $(res MTP-80)"

echo '[{"baseRefName":"MTP-10741"}]' > "$T/gh/MTP-79.merged-prs"
[ "$(res MTP-80)" = "MTP-10741 epic" ] && pass "squash-merged into the Epic (PR): back to the Epic" || fail "squash: $(res MTP-80)"
rm "$T/gh/MTP-79.merged-prs"

(cd "$T/st" && g checkout -q MTP-10741 2>/dev/null || g checkout -q -B MTP-10741 origin/MTP-10741; g merge -q --no-edit origin/MTP-79 && g push -q origin MTP-10741 2>/dev/null)
[ "$(res MTP-80)" = "MTP-10741 epic" ] && pass "merged into the Epic without a PR (git ancestry): back to the Epic" || fail "git-merged: $(res MTP-80)"

newbranch MTP-77 MTP-10741 1
(cd "$T/st" && g checkout -q -B main origin/main && g merge -q --no-edit origin/MTP-77 && g push -q origin main 2>/dev/null)
stacked_issue MTP-83 "[$(link Blocks MTP-77 'only in main')]"
[ "$(res MTP-83)" = "MTP-10741 epic" ] && pass "merged into main only: counts as merged" || fail "main: $(res MTP-83)"

newbranch MTP-76 MTP-10741 0
stacked_issue MTP-84 "[$(link Blocks MTP-76 'empty')]"
[ "$(res MTP-84)" = "MTP-10741 epic" ] && pass "blocker branch with no work of its own: not stacked" || fail "empty: $(res MTP-84)"

stacked_issue MTP-81 "[$(link Relates MTP-75 'x')]"
newbranch MTP-75 MTP-10741 1
[ "$(bash "$R" MTP-81 | jq -r .source)" = epic ] && pass "a 'relates to' link doesn't stack" || fail "relates"

newbranch MTP-74 MTP-10741 1
stacked_issue MTP-82 "[$(link Blocks MTP-75 a), $(link Blocks MTP-74 b)]"
{ bash "$R" MTP-82 2>&1 || true; } | grep -q "blocked by MTP-75 and MTP-74, all unmerged" && pass "two unmerged blockers: refused, asks for --base" || fail "two blockers"
stacked_issue MTP-85 "[$(link Blocks MTP-75 a)]"
[ "$(WF_BASE=foo res MTP-85)" = "foo override" ] && pass "--base beats stacking" || fail "override vs stacked"
jq --arg a "$T/a" '.repos = {a: {path: $a}}' "$T/config.json" > "$T/c2" && mv "$T/c2" "$T/config.json"

# Resume: stored base is reused while the ticket branch exists, even after a re-parent.
# (The WF_BASE run above stored "foo"; a normal run without a branch re-resolves.)
[ "$(bash "$R" MTP-10788 | jq -r .base)" = MTP-10741 ] && pass "normal run replaces an earlier override" || fail "override not replaced"
git -C "$T/a" -c user.email=t@t -c user.name=t commit -q --allow-empty -m init
git -C "$T/a" branch MTP-10788
issue MTP-10788 Sub-task "Divider Component" MTP-30   # re-parented away from the epic
out="$(bash "$R" MTP-10788)"
[ "$(jq -r '.base + " " + (.reused|tostring)' <<<"$out")" = "MTP-10741 true" ] && pass "resume reuses the stored base" || fail "resume: $out"
# No branch -> resolved fresh.
git -C "$T/a" branch -q -D MTP-10788
out="$(bash "$R" MTP-10788)"
[ "$(jq -r .base <<<"$out")" = main ] && pass "fresh run re-resolves" || fail "fresh: $(summary "$out")"

# Old config: baseBranch present, no defaultBase -> main.
cat > "$T/config.json" <<EOF
{ "baseBranch": "MTP-10741", "jira": { "site": "https://example.atlassian.net" }, "repos": {} }
EOF
out="$(bash "$R" MTP-30)"
[ "$(jq -r .base <<<"$out")" = main ] && pass "old config: baseBranch ignored, main used" || fail "old config: $out"

[ "$fails" -eq 0 ] && echo "resolve_test: all passed" || { echo "resolve_test: $fails failed"; exit 1; }

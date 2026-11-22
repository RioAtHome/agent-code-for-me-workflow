#!/usr/bin/env bash
# Tests install.sh into a temp CLAUDE_SKILLS_DIR: rerun keeps the developer's files.
set -euo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
D="$(mktemp -d)"
trap 'rm -rf "$D"' EXIT
fails=0
pass() { echo "ok   $*"; }
fail() { echo "FAIL $*"; fails=$((fails + 1)); }

mkdir -p "$D/home"
HOME="$D/home" git config --global user.name "Jaz Example"
HOME="$D/home" CLAUDE_SKILLS_DIR="$D" CLAUDE_AGENTS_DIR="$D/agents" TICKET_BIN_DIR="$D/bin" bash "$here/../install.sh" >/dev/null 2>&1
[ "$(jq -r .author "$D/ticket/config.json")" = Jaz ] && pass "new config: author from git user.name" || fail "author: $(jq -r .author "$D/ticket/config.json")"
for f in ticket/SKILL.md ticket/config.json ticket/AGENT_RULES.md ticket/pr-template.md ticket/.env ticket/.env.example \
         ticket/scripts/lib.sh ticket/scripts/jira.sh ticket/scripts/pending.sh ticket/scripts/branch.sh \
         ticket/scripts/pr.sh ticket/scripts/slack.sh ticket/scripts/doctor.sh rule/SKILL.md; do
  [ -f "$D/$f" ] || fail "missing $f"
done
pass "all files installed"
grep -q "^tools: Read, Grep, Glob$" "$D/agents/ticket-pr-reviewer.md" && pass "PR reviewer agent installed, read-only tools" || fail "PR reviewer agent"
[ -x "$D/ticket/scripts/pr-review.sh" ] && pass "pr-review.sh installed" || fail "pr-review.sh"
grep -q "__TICKET_SCRIPTS_DIR__" "$D/ticket/SKILL.md" && fail "hook path placeholder left in SKILL.md" || pass "hook path filled in"
grep -qF "'$D/ticket/scripts/notify.sh' stop" "$D/ticket/SKILL.md" && pass "Stop hook points at installed notify.sh" || fail "hook path wrong"
[ -x "$D/bin/ticket" ] && "$D/bin/ticket" help | grep -q "ticket resume" && pass "ticket command installed and runs" || fail "ticket command"
[ "$(stat -f '%Lp' "$D/ticket/.env" 2>/dev/null || stat -c '%a' "$D/ticket/.env")" = 600 ] && pass ".env is 600" || fail ".env mode"
[ -x "$D/ticket/scripts/branch.sh" ] && pass "scripts executable" || fail "not executable"

echo '{"baseBranch":"EDITED"}' > "$D/ticket/config.json"
echo "edited rules" > "$D/ticket/AGENT_RULES.md"
echo "JIRA_EMAIL=me" > "$D/ticket/.env"
echo "stale" > "$D/ticket/SKILL.md"
echo "stale" > "$D/ticket/scripts/pr.sh"

CLAUDE_SKILLS_DIR="$D" CLAUDE_AGENTS_DIR="$D/agents" TICKET_BIN_DIR="$D/bin" bash "$here/../install.sh" >/dev/null 2>&1
[ "$(cat "$D/ticket/config.json")" = '{"baseBranch":"EDITED"}' ] && pass "config.json kept untouched" || fail "config.json changed"
grep -q "edited rules" "$D/ticket/AGENT_RULES.md" && pass "AGENT_RULES.md kept" || fail "AGENT_RULES.md overwritten"
grep -q "JIRA_EMAIL=me" "$D/ticket/.env" && pass ".env kept" || fail ".env overwritten"
grep -q "name: ticket" "$D/ticket/SKILL.md" && pass "SKILL.md refreshed" || fail "SKILL.md not refreshed"
grep -q "pr.sh <KEY>" "$D/ticket/scripts/pr.sh" && pass "scripts refreshed" || fail "scripts not refreshed"

# Repo paths come from the folder this repo was cloned into.
W="$D/ws"; mkdir -p "$W/manara-frontend/.git" "$W/workflow"
cp -R "$here/../install.sh" "$here/../skills" "$here/../agents" "$W/workflow/"
HOME="$D/home" CLAUDE_SKILLS_DIR="$D/s2" CLAUDE_AGENTS_DIR="$D/agents" TICKET_BIN_DIR="$D/bin2" bash "$W/workflow/install.sh" </dev/null >/dev/null 2>&1
[ "$(jq -r .repos.fe.path "$D/s2/ticket/config.json")" = "$W/manara-frontend" ] && pass "repo path detected next to the clone" || fail "fe path: $(jq -r .repos.fe.path "$D/s2/ticket/config.json")"
[ "$(jq -r .repos.be.path "$D/s2/ticket/config.json")" = "~/code/manara/manara-backend" ] && pass "missing sibling keeps default path" || fail "be path changed"

echo "#!/bin/sh" > "$D/bin/ticket"
CLAUDE_SKILLS_DIR="$D" CLAUDE_AGENTS_DIR="$D/agents" TICKET_BIN_DIR="$D/bin" bash "$here/../install.sh" >/dev/null 2>&1
[ "$(cat "$D/bin/ticket")" = "#!/bin/sh" ] && pass "foreign ticket command not replaced" || fail "foreign ticket replaced"

[ "$fails" -eq 0 ] && echo "install_test: all passed" || { echo "install_test: $fails failed"; exit 1; }

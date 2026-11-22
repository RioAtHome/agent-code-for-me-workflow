#!/usr/bin/env bash
# Tests pr.sh (stubbed gh + jira.sh, local bare remote) and slack.sh (dry run,
# plus one real call with a bogus token to check Slack's error surfaces).
set -euo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
T="$(mktemp -d)"
trap 'rm -rf "$T"' EXIT
fails=0
pass() { echo "ok   $*"; }
fail() { echo "FAIL $*"; fails=$((fails + 1)); }
g() { git -c user.email=t@t -c user.name=t "$@"; }

SUMMARY='Fix R&D {thing} & "quotes"'
mkdir -p "$T/skill/scripts" "$T/bin"
cp "$here/../skills/ticket/scripts/"*.sh "$T/skill/scripts/"
cp "$here/stub_resolve.sh" "$T/skill/scripts/resolve-base.sh"
cat > "$T/skill/scripts/jira.sh" <<EOF
#!/usr/bin/env bash
jq -n --arg s '$SUMMARY' '{key: "MTP-7", summary: \$s}'
EOF
# Stateful gh stub: records created PRs in \$T/prs.
cat > "$T/bin/gh" <<EOF
#!/usr/bin/env bash
db="$T/prs"; touch "\$db"
case "\$1 \$2" in
  "pr list")
    head=""; while [ \$# -gt 0 ]; do [ "\$1" = "--head" ] && head="\$2"; shift; done
    u="\$(grep "^\$head " "\$db" | head -1 | cut -d' ' -f2)"
    [ -n "\$u" ] && echo "\$u" || true ;;
  "pr create")
    shift 2; args="\$*"
    while [ \$# -gt 0 ]; do case "\$1" in --head) h="\$2";; --title) t="\$2";; --body-file) cp "\$2" "$T/body";; --base) b="\$2";; esac; shift; done
    n=\$(( \$(wc -l < "\$db") + 1 ))
    echo "\$h https://github.com/o/r/pull/\$n" >> "\$db"
    printf '%s' "\$t" > "$T/title"; echo "\$b" > "$T/base"; echo "\$args" > "$T/args"
    echo "https://github.com/o/r/pull/\$n" ;;
  *) echo "unexpected gh \$*" >&2; exit 1 ;;
esac
EOF
chmod +x "$T/skill/scripts/"*.sh "$T/bin/gh"

g init -q --bare "$T/a.git"; g clone -q "$T/a.git" "$T/a" 2>/dev/null
(cd "$T/a" && g commit -q --allow-empty -m init && g push -q origin HEAD:EPIC-1 2>/dev/null && g fetch -q)

mkdir -p "$T/wt/MTP-7" && ln -s "$T/a" "$T/wt/MTP-7/a"
cat > "$T/skill/config.json" <<EOF
{ "branchPattern": "{ticketKey}",
  "author": "Dev", "prTitlePattern": "{author}/[{ticketKey}]: {ticketSummary}", "pr": {"draft": false},
  "jira": { "site": "https://example.atlassian.net/" },
  "worktreeRoot": "$T/wt", "repos": { "a": { "path": "$T/a" } },
  "slack": { "channel": "C123", "messagePattern": "{prTitle}\n{prUrl}" } }
EOF
export PATH="$T/bin:$PATH" WF_ENV_FILE="$T/none.env" WF_STATE_DIR="$T/state"
PR="$T/skill/scripts/pr.sh"

# wrong branch
{ bash "$PR" MTP-7 a 2>&1 || true; } | grep -q "expected ticket branch 'MTP-7'" && pass "pr: refuses off the ticket branch" || fail "wrong branch"

g -C "$T/a" checkout -q -b MTP-7 origin/EPIC-1
# no commits ahead
{ bash "$PR" MTP-7 a 2>&1 || true; } | grep -q "no commits ahead of origin/EPIC-1" && pass "pr: refuses with no commits" || fail "no commits"
# dirty
(cd "$T/a" && echo x > f && g add f && g commit -q -m work && echo y > f)
{ bash "$PR" MTP-7 a 2>&1 || true; } | grep -q "uncommitted" && pass "pr: refuses dirty tree" || fail "dirty"
g -C "$T/a" checkout -q f

printf '## Ticket\n{ticketUrl}\n\nSummary: {ticketSummary}\n' > "$T/body.md"
u1="$(bash "$PR" MTP-7 a "$T/body.md" 2>/dev/null)"
u2="$(bash "$PR" MTP-7 a "$T/body.md" 2>/dev/null)"
[ "$u1" = "https://github.com/o/r/pull/1" ] && pass "pr: stdout is only the URL" || fail "pr stdout: [$u1]"
[ "$u1" = "$u2" ] && [ "$(wc -l < "$T/prs" | tr -d ' ')" = 1 ] && pass "pr: rerun returns same URL, one PR" || fail "rerun: $u1 / $u2 / $(cat "$T/prs")"
[ "$(cat "$T/title")" = "Dev/[MTP-7]: $SUMMARY" ] && pass "pr: title [$(cat "$T/title")]" || fail "title: $(cat "$T/title")"
grep -q "^https://example.atlassian.net/browse/MTP-7$" "$T/body" && grep -qF "Summary: $SUMMARY" "$T/body" && pass "pr: body placeholders filled" || fail "body: $(cat "$T/body")"
[ "$(cat "$T/base")" = EPIC-1 ] && pass "pr: base is EPIC-1" || fail "base"
[ "$(git -C "$T/a" rev-parse origin/MTP-7)" = "$(git -C "$T/a" rev-parse HEAD)" ] && pass "pr: branch pushed" || fail "not pushed"
grep -q -- "--draft" "$T/args" && fail "pr: --draft passed when draft=false" || pass "pr: no --draft"

# base branch guard
g -C "$T/a" checkout -q -b EPIC-1 origin/EPIC-1 2>/dev/null || g -C "$T/a" checkout -q EPIC-1
{ WF_BASE=MTP-7 bash "$PR" MTP-7 a 2>&1 || true; } | grep -qE "base branch|expected" && pass "pr: refuses base branch" || fail "base guard"

# slack dry run
S="$T/skill/scripts/slack.sh"
out="$(WF_DRY_RUN=1 bash "$S" MTP-7 https://x/pull/1 https://y/pull/2)"
expected="channel: C123
message:
Dev/[MTP-7]: $SUMMARY
https://x/pull/1
https://y/pull/2"
[ "$out" = "$expected" ] && pass "slack: dry run message exact" || { fail "slack dry run:"; echo "$out"; }

# slack with no token: skip quietly, exit 0, post nothing
if out="$(SLACK_USER_TOKEN='' bash "$S" MTP-7 https://x/pull/1 2>"$T/slack.err")"; then
  [ -z "$out" ] && grep -q "slack: skipped" "$T/slack.err" && pass "slack: no token -> skipped, exit 0" || fail "slack skip output: [$out] $(cat "$T/slack.err")"
else
  fail "slack: no token should exit 0: $(cat "$T/slack.err")"
fi

# slack bad token (real request, harmless)
if out="$(SLACK_USER_TOKEN=xoxp-not-a-real-token bash "$S" MTP-7 https://x/pull/1 2>&1)"; then fail "slack: bad token should fail"; else
  case "$out" in *"Slack chat.postMessage failed: invalid_auth"*|*"not_authed"*) pass "slack: bad token -> $out" ;; *) fail "slack bad token: $out" ;; esac
fi

[ "$fails" -eq 0 ] && echo "pr_slack_test: all passed" || { echo "pr_slack_test: $fails failed"; exit 1; }

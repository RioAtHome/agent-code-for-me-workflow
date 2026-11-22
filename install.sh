#!/usr/bin/env bash
# install.sh: install /ticket and /rule into ~/.claude/skills (or $CLAUDE_SKILLS_DIR),
# the ticket-pr-reviewer agent into ~/.claude/agents (or $CLAUDE_AGENTS_DIR),
# and the `ticket` command into ~/.local/bin (or $TICKET_BIN_DIR).
# Safe to rerun: refreshes SKILL.md files, scripts and templates, but never
# overwrites config.json, AGENT_RULES.md or .env.
set -euo pipefail
src="$(cd "$(dirname "$0")" && pwd)/skills"
dest="${CLAUDE_SKILLS_DIR:-$HOME/.claude/skills}"
bindir="${TICKET_BIN_DIR:-$HOME/.local/bin}"
agents_dir="${CLAUDE_AGENTS_DIR:-$HOME/.claude/agents}"

[ -d "$src/ticket" ] && [ -d "$src/rule" ] || { echo "install.sh: skills/ not found next to install.sh" >&2; exit 1; }

mkdir -p "$dest/ticket/scripts" "$dest/rule"

# Always refreshed.
# Hook commands can't use ${CLAUDE_SKILL_DIR}, so write the absolute path in.
scripts_dir="$dest/ticket/scripts"
case "$scripts_dir" in *"'"*|*"|"*|*"&"*|*\\*) echo "install.sh: unsupported character in $scripts_dir" >&2; exit 1 ;; esac
sed "s|__TICKET_SCRIPTS_DIR__|$scripts_dir|g" "$src/ticket/SKILL.md" > "$dest/ticket/SKILL.md"
cp "$src/ticket/pr-template.md" "$dest/ticket/pr-template.md"
cp "$src/ticket/report-template.md" "$dest/ticket/report-template.md"
cp "$src/ticket/.env.example" "$dest/ticket/.env.example"
# Copy then rename: a running watcher loop keeps reading its old file instead
# of a script rewritten under it.
for f in "$src/ticket/scripts/"*.sh; do
  cp "$f" "$dest/ticket/scripts/.$(basename "$f").new"
  chmod 755 "$dest/ticket/scripts/.$(basename "$f").new"
  mv -f "$dest/ticket/scripts/.$(basename "$f").new" "$dest/ticket/scripts/$(basename "$f")"
done
chmod 644 "$dest/ticket/scripts/lib.sh"
cp "$src/rule/SKILL.md" "$dest/rule/SKILL.md"
echo "updated   SKILL.md files, scripts, pr-template.md, report-template.md, .env.example"
# Subagents /ticket uses (the PR reviewer): user-level, so they work from any repo.
mkdir -p "$agents_dir"
for f in "$src/../agents/"*.md; do
  cp "$f" "$agents_dir/$(basename "$f")"
  echo "updated   $agents_dir/$(basename "$f")"
done

# Created once, then owned by the developer.
new_config=""
for f in config.json AGENT_RULES.md; do
  if [ -e "$dest/ticket/$f" ]; then
    echo "kept      $dest/ticket/$f"
  else
    cp "$src/ticket/$f" "$dest/ticket/$f"
    echo "created   $dest/ticket/$f"
    [ "$f" != config.json ] || new_config=1
  fi
done

# A new config gets the developer's first name for commit and PR titles
# ("{author}/[KEY]: ..."), from git. Edit "author" in config.json to change it.
if [ -n "$new_config" ] && command -v jq >/dev/null 2>&1; then
  author="$( (git config --global user.name 2>/dev/null || true) | awk '{print $1}')"
  if [ -n "$author" ]; then
    tmp="$(mktemp)"
    jq --arg a "$author" '.author = $a' "$dest/ticket/config.json" > "$tmp" && cat "$tmp" > "$dest/ticket/config.json"
    rm -f "$tmp"
    echo "set       author \"$author\" in config.json (commit and PR titles: $author/[KEY]: ...)"
  fi
fi

# A new config points at the repos cloned next to this one (the documented
# layout), wherever that folder is. Repos not found there keep the default path.
if [ -n "$new_config" ] && command -v jq >/dev/null 2>&1; then
  workspace="$(cd "$src/../.." && pwd)"
  tmp="$(mktemp)"
  cp "$dest/ticket/config.json" "$tmp"
  for alias in $(jq -r '.repos | keys[]' "$tmp"); do
    name="$(jq -r --arg a "$alias" '.repos[$a].path | split("/") | last' "$tmp")"
    if [ -d "$workspace/$name/.git" ]; then
      jq --arg a "$alias" --arg p "$workspace/$name" '.repos[$a].path = $p' "$tmp" > "$tmp.2" && mv "$tmp.2" "$tmp"
      echo "set       repos.$alias.path $workspace/$name"
    else
      echo "note      $name not found in $workspace; set repos.$alias.path in config.json" >&2
    fi
  done
  n="$(jq '.designSources // [] | length' "$tmp")"
  i=0
  while [ "$i" -lt "$n" ]; do
    name="$(jq -r --argjson i "$i" '.designSources[$i].path | split("/") | last' "$tmp")"
    if [ -d "$workspace/$name" ]; then
      jq --argjson i "$i" --arg p "$workspace/$name" '.designSources[$i].path = $p' "$tmp" > "$tmp.2" && mv "$tmp.2" "$tmp"
    fi
    i=$((i + 1))
  done
  cat "$tmp" > "$dest/ticket/config.json"
  rm -f "$tmp"
fi

if [ -e "$dest/ticket/.env" ]; then
  echo "kept      $dest/ticket/.env"
else
  (umask 077; cp "$src/ticket/.env.example" "$dest/ticket/.env")
  echo "created   $dest/ticket/.env"
fi
chmod 600 "$dest/ticket/.env"

# Ask for Jira credentials when they're missing and someone is at the keyboard.
env_get() { sed -n "s/^$1=//p" "$dest/ticket/.env" | tail -n 1; }
env_set() { # env_set KEY VALUE: replace the KEY= line, or append one; value passed via the environment
  K="$1" V="$2" awk 'BEGIN { k = ENVIRON["K"]; v = ENVIRON["V"] }
    index($0, k "=") == 1 { if (!done) print k "=" v; done = 1; next } { print }
    END { if (!done) print k "=" v }' "$dest/ticket/.env" > "$dest/ticket/.env.tmp"
  cat "$dest/ticket/.env.tmp" > "$dest/ticket/.env"
  rm -f "$dest/ticket/.env.tmp"
}
prompted=""
if [ -t 0 ] && [ -t 1 ] && { [ -z "$(env_get JIRA_EMAIL)" ] || [ -z "$(env_get JIRA_API_TOKEN)" ]; }; then
  echo
  echo "Jira credentials (stored only in $dest/ticket/.env, mode 600)."
  if [ -z "$(env_get JIRA_EMAIL)" ]; then
    guess="$(git config --global user.email 2>/dev/null || true)"
    printf 'Jira email%s: ' "${guess:+ [$guess]}"
    read -r email || email=""
    email="${email:-$guess}"
    [ -z "$email" ] || env_set JIRA_EMAIL "$email"
  fi
  if [ -z "$(env_get JIRA_API_TOKEN)" ]; then
    echo "Create a token at https://id.atlassian.com/manage-profile/security/api-tokens"
    printf 'Jira API token (input hidden, Enter to skip): '
    read -rs token || token=""
    echo
    [ -z "$token" ] || env_set JIRA_API_TOKEN "$token"
  fi
  prompted=1
fi

# The `ticket` command: a stub that runs the installed cli.sh. An existing
# `ticket` that isn't ours is left alone.
marker="# installed by agent-code-for-me-workflow"
mkdir -p "$bindir"
if [ -e "$bindir/ticket" ] && ! grep -qF "$marker" "$bindir/ticket"; then
  echo "skipped   $bindir/ticket exists and is not ours; not replacing it" >&2
else
  printf '#!/usr/bin/env bash\n%s\nexec "%s/cli.sh" "$@"\n' "$marker" "$scripts_dir" > "$bindir/ticket"
  chmod 755 "$bindir/ticket"
  echo "updated   $bindir/ticket"
fi
case ":$PATH:" in *":$bindir:"*) ;; *) echo "note      $bindir is not on your PATH; add it to use the ticket command" >&2 ;; esac

# Restart a running background watcher so it uses the new scripts.
if [ -z "${CLAUDE_SKILLS_DIR:-}" ] && [ "$(uname -s)" = Darwin ] && launchctl print "gui/$(id -u)/local.claude-ticket-watch" >/dev/null 2>&1; then
  launchctl kickstart -k "gui/$(id -u)/local.claude-ticket-watch" && echo "restarted background watcher"
fi

if [ -n "$prompted" ]; then
  echo
  echo "Health check:"
  "$scripts_dir/doctor.sh" || echo "Fix the FAIL lines above, then run: ticket doctor"
fi

cat <<EOF

Next steps:
  1. Secrets:   $dest/ticket/.env
       JIRA_EMAIL, JIRA_API_TOKEN if not filled in above
       SLACK_USER_TOKEN (optional; xoxp-, user scope chat:write; empty = don't post to Slack)
  2. Config:    $dest/ticket/config.json
       check author and repos.*.path (slack.channel only if you use Slack)
  3. Check:     ticket doctor
  4. Run it:    set a Jira ticket to In Progress, then in a terminal: ticket
                (or /ticket inside Claude Code; see: ticket help)
EOF

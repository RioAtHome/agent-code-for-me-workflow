#!/usr/bin/env bash
# repo-map.sh <KEY> <alias>
# A compact index of a repo, built from the ticket's worktree (so it matches the
# branch being worked on) in milliseconds, with no AI. Read it instead of
# exploring: then open only the AGENTS.md sections and files you need.
#   - agent guidance files (AGENTS.md/CLAUDE.md, nested ones too), with the
#     AGENTS.md headings and their line numbers, for Read with offset/limit
#   - npm scripts
#   - CI workflows that run on pull requests: path filters, jobs, run steps
#   - the folder layout (tracked files only), with file counts
set -euo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
. "$here/lib.sh"
need_cmd git

# repo-map.sh --path <dir> maps any checkout, e.g. a read-only reference copy.
if [ "${1:-}" = "--path" ]; then
  [ $# -eq 2 ] || die "usage: repo-map.sh --path <dir>"
  p="$2"
else
  [ $# -eq 2 ] || die "usage: repo-map.sh <KEY> <alias> | --path <dir>"
  key="$1"; alias="$2"
  require_key "$key"
  p="$(ticket_repo_path "$key" "$alias")"
  is_git_repo "$p" || p="$(repo_path "$alias")"
fi
is_git_repo "$p" || die "no git repo at $p"
cd "$p"

echo "# Repo map: $(basename "$p") ($(git symbolic-ref --quiet --short HEAD || echo detached), $(git rev-parse --short HEAD))"
echo "Path: $p"

echo
echo "## Agent guidance"
{ git ls-files | grep -E '(^|/)(AGENTS|CLAUDE)\.md$' || echo "(none)"; } | while IFS= read -r f; do
  [ "$f" != "(none)" ] || { echo "- none"; continue; }
  echo "- $f ($(wc -l < "$f" | tr -d ' ') lines, $(wc -w < "$f" | tr -d ' ') words)"
done
if [ -f AGENTS.md ]; then
  echo
  echo "### AGENTS.md sections (line: heading)"
  grep -n -E '^#{1,3} ' AGENTS.md | sed -E 's/^([0-9]+):/\1: /' || true
fi

if [ -f package.json ]; then
  echo
  echo "## npm scripts"
  jq -r '.scripts // {} | to_entries[] | "- \(.key): \(.value | if length > 90 then .[0:90] + "…" else . end)"' package.json
fi

if [ -d .github/workflows ]; then
  echo
  echo "## CI workflows on pull requests (read the file for exact steps)"
  for f in .github/workflows/*.yml .github/workflows/*.yaml; do
    [ -f "$f" ] || continue
    grep -qE '^[[:space:]]*pull_request(_target)?:?' "$f" || continue
    echo "### $f"
    # path filters under on.pull_request (indented list after paths:)
    awk '/^on:/{on=1} on&&/^[a-z]/&&!/^on:/{on=0}
         on&&/paths(-ignore)?:/{k=$1; inp=1; next}
         on&&inp&&/^[[:space:]]*- /{gsub(/^[[:space:]]*- /,""); printf "  %s %s\n", k, $0; next}
         {inp=0}' "$f" | head -12
    awk '/^jobs:/{j=1; next} j&&/^[^ #]/{j=0} j&&/^  [A-Za-z0-9_-]+:[[:space:]]*$/{sub(/:.*/,""); sub(/^  /,""); print "  job: " $0}' "$f" | head -12 || true
    grep -E '^[[:space:]]+(- )?run: ' "$f" | sed -E 's/^[[:space:]]+(- )?run: /    run: /' | grep -v 'run: [|>]' | head -25 || true
  done
fi

echo
echo "## Layout (tracked files per folder, 2 levels; src/ to 3)"
git ls-files | awk -F/ '
  NF>1 { d=$1; if (NF>2) d=d"/"$2; if ($1=="src" && NF>3) d=d"/"$3; c[d]++ }
  END { for (d in c) printf "%s\t%d\n", d, c[d] }' | sort | awk -F'\t' '{printf "- %s/ (%d)\n", $1, $2}' | head -80

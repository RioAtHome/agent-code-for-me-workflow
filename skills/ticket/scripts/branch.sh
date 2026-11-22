#!/usr/bin/env bash
# branch.sh <KEY> <repo-alias> [repo-alias...]
# Give the ticket its own worktree in each repo, on the ticket branch cut from
# the ticket's resolved base (or the existing branch). The developer's checkouts are
# never switched or required to be clean. See worktree.sh.
set -euo pipefail
exec "$(cd "$(dirname "$0")" && pwd)/worktree.sh" create "$@"

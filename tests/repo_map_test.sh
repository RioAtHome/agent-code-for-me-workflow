#!/usr/bin/env bash
# Tests repo-map.sh: guidance files with section line numbers, npm scripts,
# PR workflows (paths, jobs, run steps, not triggers), folder layout.
set -euo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
T="$(mktemp -d)"
trap 'rm -rf "$T"' EXIT
fails=0
pass() { echo "ok   $*"; }
fail() { echo "FAIL $*"; fails=$((fails + 1)); }

R="$T/manara-frontend"
mkdir -p "$R/.github/workflows" "$R/src/components/Button" "$R/packages/ui"
printf '# AGENTS.md\n\nIntro\n\n## 1. Boundary\ntext\n### Detail\n## Not yet settled\n' > "$R/AGENTS.md"
echo "Read AGENTS.md" > "$R/CLAUDE.md"
echo "nested" > "$R/packages/ui/AGENTS.md"
echo '{"scripts":{"lint":"oxlint","typecheck":"tsc -b"}}' > "$R/package.json"
cat > "$R/.github/workflows/ci.yml" <<'YML'
on:
  pull_request:
    paths:
      - 'src/**'
  push:
    branches: [main]
jobs:
  checks:
    runs-on: ubuntu-latest
    steps:
      - run: npm ci
      - run: npm run lint
YML
cat > "$R/.github/workflows/release.yml" <<'YML'
on:
  release:
jobs:
  publish:
    steps:
      - run: npm publish
YML
touch "$R/src/components/Button/Button.tsx" "$R/src/components/Button/index.ts"
git -C "$R" init -q && git -C "$R" add -A && git -C "$R" -c user.email=t@t -c user.name=t commit -q -m init
echo "{ \"worktreeRoot\": \"$T/wt\", \"repos\": { \"fe\": { \"path\": \"$R\" } } }" > "$T/config.json"
out="$(WF_CONFIG="$T/config.json" WF_ENV_FILE="$T/none" WF_STATE_DIR="$T/state" bash "$here/../skills/ticket/scripts/repo-map.sh" MTP-1 fe)"

echo "$out" | grep -qx "5: ## 1. Boundary" && echo "$out" | grep -qx "8: ## Not yet settled" && pass "AGENTS.md sections with line numbers" || fail "sections: $out"
echo "$out" | grep -q "packages/ui/AGENTS.md" && pass "nested AGENTS.md listed" || fail "nested"
echo "$out" | grep -qx -- "- lint: oxlint" && pass "npm scripts" || fail "scripts"
echo "$out" | grep -q "### .github/workflows/ci.yml" && ! echo "$out" | grep -q "release.yml" && pass "only PR workflows" || fail "workflows"
echo "$out" | grep -qx "  job: checks" && ! echo "$out" | grep -q "job: pull_request" && pass "jobs, not triggers" || fail "jobs: $out"
echo "$out" | grep -qxF "  paths: 'src/**'" && echo "$out" | grep -qx "    run: npm run lint" && pass "path filters and run steps" || fail "paths/runs"
echo "$out" | grep -q "src/components/Button/ (2)" && pass "layout with file counts" || fail "layout: $out"
[ "$(echo "$out" | wc -w | tr -d ' ')" -lt 300 ] && pass "compact" || fail "too long"

[ "$fails" -eq 0 ] && echo "repo_map_test: all passed" || { echo "repo_map_test: $fails failed"; exit 1; }

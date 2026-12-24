#!/usr/bin/env bash
# Tests ci.sh with a stubbed gh: pending -> pass, failure with log, no checks, timeout.
set -euo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
T="$(mktemp -d)"
trap 'rm -rf "$T"' EXIT
fails=0
pass() { echo "ok   $*"; }
fail() { echo "FAIL $*"; fails=$((fails + 1)); }

mkdir -p "$T/bin"
git init -q "$T/a"
git -C "$T/a" -c user.email=t@t -c user.name=t commit -q --allow-empty -m init
mkdir -p "$T/wt/MTP-1" && ln -s "$T/a" "$T/wt/MTP-1/a"
cat > "$T/config.json" <<EOF
{ "worktreeRoot": "$T/wt", "repos": { "a": { "path": "$T/a" } }, "ci": { "timeoutMinutes": 1 } }
EOF
# gh stub. Scenario in $T/scenario; poll counter in $T/n.
cat > "$T/bin/gh" <<EOF
#!/usr/bin/env bash
sc="\$(cat "$T/scenario")"
case "\$1 \$2" in
  "pr list") [ "\$sc" = noprs ] || echo "https://github.com/o/r/pull/7" ;;
  "pr checks")
    n=\$(( \$(cat "$T/n" 2>/dev/null || echo 0) + 1 )); echo "\$n" > "$T/n"
    case "\$sc" in
      pass)
        if [ "\$n" -lt 2 ]; then echo '[{"name":"lint","bucket":"pending","link":"x","workflow":"ci"},{"name":"format","bucket":"pass","link":"x","workflow":"ci"}]'; exit 8; fi
        echo '[{"name":"lint","bucket":"pass","link":"x","workflow":"ci"},{"name":"format","bucket":"pass","link":"x","workflow":"ci"}]' ;;
      fail)
        echo '[{"name":"format:check","bucket":"fail","link":"https://github.com/o/r/actions/runs/11/job/22","workflow":"ci"},{"name":"lint","bucket":"pass","link":"x","workflow":"ci"}]'; exit 1 ;;
      none) echo "no checks reported on the 'MTP-1' branch" >&2; exit 1 ;;
      stuck) echo '[{"name":"e2e","bucket":"pending","link":"x","workflow":"ci"}]'; exit 8 ;;
    esac ;;
  "run view") printf 'line1\n[warn] src/CalloutMessage.tsx\nCode style issues found\n' ;;
  *) echo "unexpected gh \$*" >&2; exit 1 ;;
esac
EOF
chmod +x "$T/bin/gh"
export PATH="$T/bin:$PATH" WF_CONFIG="$T/config.json" WF_ENV_FILE="$T/none.env" WF_STATE_DIR="$T/state" WF_CI_POLL_SECONDS=0
C="$here/../skills/ticket/scripts/ci.sh"
git -C "$T/a" checkout -q -b MTP-1

echo pass > "$T/scenario"; rm -f "$T/n"
if out="$(bash "$C" MTP-1 a 2>/dev/null)"; then
  [ "$(jq -r .status <<<"$out")" = pass ] && [ "$(cat "$T/n")" = 2 ] && pass "waits for pending, then pass" || fail "pass: $out"
else fail "pass scenario exited non-zero: $out"; fi

echo fail > "$T/scenario"; rm -f "$T/n"
if out="$(bash "$C" MTP-1 a 2>/dev/null)"; then fail "fail scenario exited 0"; else
  [ "$(jq -r .status <<<"$out")" = fail ] && pass "failure exits non-zero" || fail "fail status: $out"
  [ "$(jq -r '.failed[0].name' <<<"$out")" = "format:check" ] && jq -r '.failed[0].log' <<<"$out" | grep -q "Code style issues" \
    && pass "failed check comes with its log" || fail "fail details: $out"
fi

echo none > "$T/scenario"; rm -f "$T/n"
# WF_CI_GRACE_SECONDS=0 skips the wait for checks to register.
out="$(WF_CI_GRACE_SECONDS=0 bash "$C" MTP-1 a 2>/dev/null)" && [ "$(jq -r .status <<<"$out")" = none ] \
  && pass "no checks -> status none, exit 0" || fail "none: $out"

echo stuck > "$T/scenario"; rm -f "$T/n"
jq '.ci.timeoutMinutes = 0' "$T/config.json" > "$T/c" && mv "$T/c" "$T/config.json"
if out="$(bash "$C" MTP-1 a 2>"$T/err")"; then fail "timeout exited 0"; else
  [ "$(jq -r .status <<<"$out")" = timeout ] && grep -q "still running" "$T/err" && pass "timeout reported" || fail "timeout: $out $(cat "$T/err")"
fi

echo noprs > "$T/scenario"
{ bash "$C" MTP-1 a 2>&1 || true; } | grep -q "no open PR" && pass "no PR -> clear error" || fail "no PR"

[ "$fails" -eq 0 ] && echo "ci_test: all passed" || { echo "ci_test: $fails failed"; exit 1; }

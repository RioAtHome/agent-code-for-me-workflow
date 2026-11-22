#!/usr/bin/env bash
# mode.sh <KEY> [--investigate | --implement | --detect-only]
# Decide whether a ticket is a support ticket (investigate) or feature work
# (implement), by rule, not judgement. A ticket is a support ticket when any
# matcher in investigate.match hits:
#   descriptionContains  text in the description (e.g. the "HubSpot linked tickets" panel)
#   issueTypes           its issue type
#   labels               one of its labels
#   ancestorKeys         a key anywhere up its parent chain
# --investigate / --implement force the mode. The result is stored in the
# ticket state, so a resumed session keeps its mode (a flag replaces it).
# --detect-only prints the detected mode without storing anything.
# Prints {mode, reason}.
set -euo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
. "$here/lib.sh"

[ $# -ge 1 ] && [ $# -le 2 ] || die "usage: mode.sh <KEY> [--investigate | --implement | --detect-only]"
key="$1"; flag="${2:-}"
require_key "$key"
state="$(ticket_state_file "$key")"

store() { # store <mode> <reason>
  mkdir -p "$(dirname "$state")"
  [ -s "$state" ] || echo '{}' > "$state"
  jq --arg m "$1" --arg r "$2" '.mode = $m | .mode_reason = $r' "$state" > "$state.tmp" && mv "$state.tmp" "$state"
  jq -n --arg m "$1" --arg r "$2" '{mode: $m, reason: $r}'
}

case "$flag" in
  --investigate) store investigate "forced with --investigate"; exit 0 ;;
  --implement) store implement "forced with --implement"; exit 0 ;;
  ""|--detect-only) ;;
  *) die "unknown flag: $flag" ;;
esac

# A resumed session keeps the mode it started with.
if [ -z "$flag" ] && [ -s "$state" ] && [ -n "$(jq -r '.mode // empty' "$state")" ]; then
  jq '{mode, reason: ((.mode_reason // "") + " (kept from earlier run)")}' "$state"
  exit 0
fi

m="$(jq -c '.investigate.match // {}' "$WF_CONFIG")"
info_json="$("$here/jira.sh" get "$key")"
reason=""
while IFS= read -r needle; do
  [ -n "$needle" ] || continue
  if jq -e --arg n "$needle" '.description | ascii_downcase | contains($n | ascii_downcase)' <<<"$info_json" >/dev/null; then
    reason="description contains \"$needle\""; break
  fi
done < <(jq -r '.descriptionContains // [] | .[]' <<<"$m")
if [ -z "$reason" ]; then
  t="$(jq -r '.type' <<<"$info_json")"
  jq -e --arg t "$t" '(.issueTypes // []) | index($t)' <<<"$m" >/dev/null && reason="issue type $t"
fi
if [ -z "$reason" ]; then
  l="$(jq -r --argjson m "$m" '[.labels[] | select(. as $x | ($m.labels // []) | index($x))] | first // empty' <<<"$info_json")"
  [ -z "$l" ] || reason="label $l"
fi
if [ -z "$reason" ] && [ "$(jq '(.ancestorKeys // []) | length' <<<"$m")" -gt 0 ]; then
  cur="$(jq -r '.parent.key // empty' <<<"$info_json")"
  level=0
  while [ -n "$cur" ] && [ "$level" -lt 6 ]; do
    level=$((level + 1))
    if jq -e --arg k "$cur" '.ancestorKeys | index($k)' <<<"$m" >/dev/null; then reason="under $cur"; break; fi
    cur="$(jira_api GET "/rest/api/3/issue/$cur?fields=parent" | jq -r '.fields.parent.key // empty')"
  done
fi

mode="implement"; [ -z "$reason" ] || mode="investigate"
[ -n "$reason" ] || reason="no support-ticket matcher hit"
if [ "$flag" = "--detect-only" ]; then
  jq -n --arg m "$mode" --arg r "$reason" '{mode: $m, reason: $r}'
else
  store "$mode" "$reason"
fi

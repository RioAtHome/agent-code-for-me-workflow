#!/usr/bin/env bash
# corrections.sh pending            corrections from the run log not yet reviewed
#                                   for rules: JSON [{id, ticket, stage, ts, text}]
# corrections.sh mark <id> [id...]  record them as reviewed (saved or rejected),
#                                   so /rule --from-log never proposes them again
# An id is "<ticket>@<ts>", unique per logged correction.
set -euo pipefail
. "$(cd "$(dirname "$0")" && pwd)/lib.sh"

log="$(wf_state_dir)/runs.jsonl"
done_file="$(wf_state_dir)/corrections-reviewed"

case "${1:-}" in
  pending)
    [ -s "$log" ] || { echo "[]"; exit 0; }
    reviewed="[]"
    [ ! -s "$done_file" ] || reviewed="$(jq -R . "$done_file" | jq -s .)"
    jq -s --argjson seen "$reviewed" '
      [.[] | select(.event == "correction")
       | {id: "\(.ticket)@\(.ts)", ticket, stage, ts, text}
       | select(.id as $i | $seen | index($i) | not)]' "$log"
    ;;
  mark)
    shift
    [ $# -ge 1 ] || die "usage: corrections.sh mark <id> [id...]"
    mkdir -p "$(dirname "$done_file")"
    for id in "$@"; do
      printf '%s' "$id" | grep -Eq '^[A-Z][A-Z0-9_]*-[0-9]+@[0-9T:-]+Z$' || die "not a correction id: $id"
      grep -qxF "$id" "$done_file" 2>/dev/null || echo "$id" >> "$done_file"
    done
    ;;
  *) die "usage: corrections.sh pending | mark <id> [id...]" ;;
esac

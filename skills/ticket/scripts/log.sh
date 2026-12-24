#!/usr/bin/env bash
# log.sh <event> <KEY> [json-fields]
# Append one event to the run log ($(wf_state_dir)/runs.jsonl), one JSON object
# per line, with ticket and ts added. Events:
#   started {repos, base, resumed}      plan_posted   plan_approved
#   question {text}                     correction {stage: plan|review|pr-review, text}
#   verify_round {round, result: pass|fail, failed}
#   pr_opened {url, repo}               finished {outcome: pr-opened|blocked|abandoned}
#   pr_outcome {url, outcome: merged|closed|changes-requested, review_comments}
#   pr_review {findings, blocker, should_fix, nit}   (PR reviewer agent, counts only)
#   pr_review_selected {selected, total}             (findings the developer picked)
#   investigation_started {repos}   queries_requested {round, count}
#   report_posted                   decision {outcome: report-only|data-fix|code-fix}
# Counts and outcomes only: never query text, results, report text or customer
# data. Email addresses are masked whatever the caller passes.
set -euo pipefail
. "$(cd "$(dirname "$0")" && pwd)/lib.sh"

EVENTS=" started plan_posted plan_approved question correction verify_round pr_opened pr_review pr_review_selected finished pr_outcome investigation_started queries_requested report_posted decision "
[ $# -ge 2 ] && [ $# -le 3 ] || die "usage: log.sh <event> <KEY> [json-fields]"
event="$1"; key="$2"; fields="${3:-}"
[ -n "$fields" ] || fields="{}"
case "$EVENTS" in *" $event "*) ;; *) die "unknown event '$event' (one of:$EVENTS)" ;; esac
require_key "$key"
jq -e 'type == "object"' <<<"$fields" >/dev/null 2>&1 || die "fields must be a JSON object: $fields"
case "$event" in
  correction) jq -e '(.stage == "plan" or .stage == "review" or .stage == "pr-review") and (.text | type == "string" and length > 0)' <<<"$fields" >/dev/null \
    || die "correction needs {stage: plan|review|pr-review, text: <what the developer corrected>}" ;;
  pr_review) jq -e '([.findings, .blocker, .should_fix, .nit] | all(type == "number")) and (keys - ["findings", "blocker", "should_fix", "nit"] | length == 0)' <<<"$fields" >/dev/null \
    || die "pr_review takes {findings, blocker, should_fix, nit} counts only" ;;
  pr_review_selected) jq -e '(.selected | type == "number") and (.total | type == "number")' <<<"$fields" >/dev/null \
    || die "pr_review_selected needs {selected, total}" ;;
  finished) jq -e '.outcome == "pr-opened" or .outcome == "blocked" or .outcome == "abandoned" or .outcome == "report-posted"' <<<"$fields" >/dev/null \
    || die "finished needs {outcome: pr-opened|report-posted|blocked|abandoned}" ;;
  decision) jq -e '.outcome == "report-only" or .outcome == "data-fix" or .outcome == "code-fix"' <<<"$fields" >/dev/null \
    || die "decision needs {outcome: report-only|data-fix|code-fix}" ;;
  queries_requested) jq -e '(.round | type == "number") and (.count | type == "number") and (keys - ["round", "count"] | length == 0)' <<<"$fields" >/dev/null \
    || die "queries_requested takes {round, count} only (no query text)" ;;
esac

log="$(wf_state_dir)/runs.jsonl"
mkdir -p "$(dirname "$log")"
line="$(jq -c --arg e "$event" --arg k "$key" --arg ts "$(date -u +%Y-%m-%dT%H:%M:%SZ)" \
  '{ts: $ts, event: $e, ticket: $k} + .' <<<"$fields")"
printf '%s\n' "$line" | mask_emails >> "$log"

# Keep the ticket's status (read by the watcher) in step with the log.
case "$event" in
  started) remember_session_ticket "$key" || true; set_ticket_status "$key" running "$(jq -c '{repos, base} | with_entries(select(.value != null))' <<<"$fields")" || true ;;
  plan_approved) set_ticket_status "$key" running || true ;;
  correction)
    # After the PR opens, fixing picked review findings doesn't take a watcher slot.
    if [ "$(jq -r .stage <<<"$fields")" = pr-review ]; then set_ticket_status "$key" pr-open || true
    else set_ticket_status "$key" running || true; fi ;;
  pr_review_selected) set_ticket_status "$key" pr-open || true ;;
  investigation_started) remember_session_ticket "$key" || true; set_ticket_status "$key" running '{"mode":"investigate"}' || true ;;
  decision) set_ticket_status "$key" running "$(jq -c '{decision: .outcome}' <<<"$fields")" || true ;;
  pr_opened) set_ticket_status "$key" pr-open || true ;;
  finished)
    case "$(jq -r .outcome <<<"$fields")" in
      blocked) set_ticket_status "$key" blocked || true ;;
      *) set_ticket_status "$key" "done" || true ;;
    esac ;;
esac

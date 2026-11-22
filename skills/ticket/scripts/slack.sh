#!/usr/bin/env bash
# slack.sh <KEY> <pr-url> [pr-url...]
# Post slack.messagePattern to slack.channel as the user (SLACK_USER_TOKEN).
# WF_DRY_RUN=1 prints the channel and message instead of posting.
# Slack is optional: with SLACK_USER_TOKEN empty, nothing is posted and the
# script exits 0 after saying so on stderr.
set -euo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
. "$here/lib.sh"

[ $# -ge 2 ] || die "usage: slack.sh <KEY> <pr-url> [pr-url...]"
key="$1"; shift
require_key "$key"

load_env
if [ -z "${SLACK_USER_TOKEN:-}" ] && [ "${WF_DRY_RUN:-}" != "1" ]; then
  info "slack: skipped, SLACK_USER_TOKEN is not set"
  exit 0
fi

channel="$(cfg .slack.channel)"
[ -n "$channel" ] || die "slack.channel is not set in config"
case "$channel" in C0XXXXXXX) die "slack.channel is still the placeholder in $WF_CONFIG" ;; esac
pattern="$(cfg .slack.messagePattern)"
[ -n "$pattern" ] || die "slack.messagePattern is not set in config"

urls="$(printf '%s\n' "$@")"
urls="${urls%$'\n'}"

# Only call Jira when the message needs the summary.
summary=""
title=""
case "$pattern" in
  *"{ticketSummary}"*|*"{prTitle}"*)
    summary="$("$here/jira.sh" get "$key" | jq -r '.summary')"
    [ -n "$summary" ] || die "could not read the summary of $key from Jira"
    title_pat="$(cfg .prTitlePattern)"
    title="$(render "$title_pat" author "$(author_for "$title_pat")" ticketKey "$key" ticketSummary "$summary")"
    ;;
esac
url=""
case "$pattern" in *"{ticketUrl}"*) url="$(ticket_url "$key")" ;; esac

message="$(render "$pattern" ticketKey "$key" ticketSummary "$summary" ticketUrl "$url" prTitle "$title" prUrl "$urls" | mask_emails)"

if [ "${WF_DRY_RUN:-}" = "1" ]; then
  printf 'channel: %s\n' "$channel"
  printf 'message:\n%s\n' "$message"
  exit 0
fi

resp="$(slack_api chat.postMessage "$(jq -cn --arg c "$channel" --arg t "$message" '{channel: $c, text: $t}')")"
info "posted to $channel"
jq -r '.ts' <<<"$resp"

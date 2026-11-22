#!/usr/bin/env bash
# jira.sh list                      tickets ready for pickup (JSON array)
# jira.sh get <KEY>                 one ticket with description and comments (JSON)
# jira.sh attachments <KEY>        download image/PDF attachments; prints [{filename, mimeType, size, path}]
# jira.sh transition <KEY> <STATUS> move a ticket by transition or target status name
# jira.sh comment <KEY> <file>      post a Markdown file as a comment (converted to
#                                   Jira wiki markup); prints the comment URL
set -euo pipefail
. "$(cd "$(dirname "$0")" && pwd)/lib.sh"

jql_string() { # quoted JQL string literal
  jq -rn --arg s "$1" '"\"" + ($s | gsub("\\\\"; "\\\\") | gsub("\""; "\\\"")) + "\""'
}

cmd_list() {
  local status project extra epic_type jql enc token page all fields
  status="$(cfg .jira.pickupStatus)"
  [ -n "$status" ] || die "jira.pickupStatus is not set in config"
  project="$(cfg .jira.project)"
  extra="$(cfg .jira.extraJql)"
  # Old configs scoped pickup to one epic with {baseBranch}. The base now comes
  # from each ticket's Epic, so that clause no longer applies.
  case "$extra" in *"{baseBranch}"*)
    info "jira: ignoring extraJql '$extra' ({baseBranch} is no longer used; the base comes from each ticket's Epic)"
    extra="" ;;
  esac
  epic_type="$(cfg .jira.epicType)"
  [ -n "$epic_type" ] || epic_type="Epic"
  jql="assignee = currentUser() AND status = $(jql_string "$status")"
  [ -z "$project" ] || jql="$jql AND project = $(jql_string "$project")"
  # An Epic set to In Progress is a release, not a ticket to implement.
  jql="$jql AND issuetype != $(jql_string "$epic_type")"
  [ -z "$extra" ] || jql="$jql AND ($extra)"
  jql="$jql ORDER BY updated ASC"
  enc="$(urlencode "$jql")"
  fields="summary,issuetype,parent,updated,priority"

  all="[]"
  token=""
  while :; do
    if [ -n "$token" ]; then
      page="$(jira_api GET "/rest/api/3/search/jql?jql=$enc&fields=$fields&maxResults=100&nextPageToken=$(urlencode "$token")")"
    else
      page="$(jira_api GET "/rest/api/3/search/jql?jql=$enc&fields=$fields&maxResults=100")"
    fi
    all="$(jq -c --argjson acc "$all" '$acc + [.issues[] | {
        key,
        summary: .fields.summary,
        type: .fields.issuetype.name,
        updated: .fields.updated,
        priority: (.fields.priority.name // null),
        priority_rank: ((.fields.priority.id // "99") | tonumber? // 99),
        parent: (if .fields.parent then {key: .fields.parent.key, summary: .fields.parent.fields.summary} else null end)
      }]' <<<"$page")"
    token="$(jq -r '.nextPageToken // empty' <<<"$page")"
    if [ -z "$token" ] || [ "$(jq -r '.isLast // false' <<<"$page")" = "true" ]; then
      break
    fi
  done
  jq . <<<"$all"
}

cmd_get() {
  local key="${1:-}" issue url
  require_key "$key"
  url="$(ticket_url "$key")"
  # API v2 returns description and comment bodies as plain text, not ADF.
  issue="$(jira_api GET "/rest/api/2/issue/$key?fields=summary,issuetype,status,parent,labels,components,description,comment,attachment")"
  jq --arg url "$url" '{
      key,
      url: $url,
      summary: .fields.summary,
      type: .fields.issuetype.name,
      status: .fields.status.name,
      parent: (if .fields.parent then {key: .fields.parent.key, summary: .fields.parent.fields.summary} else null end),
      labels: (.fields.labels // []),
      components: [(.fields.components // [])[] | .name],
      description: (.fields.description // ""),
      comments: [(.fields.comment.comments // [])[] | {author: .author.displayName, created, body}],
      attachments: [(.fields.attachment // [])[] | {id, filename, mimeType, size}]
    }' <<<"$issue"
}

# Images and PDFs go to a per-ticket cache outside the repos, so they never
# dirty a working tree. Already-downloaded files are reused.
attachments_dir() {
  local base; base="${WF_ATTACH_DIR:-$(wf_state_dir)}"; printf '%s/%s\n' "$base" "$1"
}

cmd_attachments() {
  local key="${1:-}" list dir line id name mime size safe path out max
  require_key "$key"
  max=$((20 * 1024 * 1024))
  list="$(jira_api GET "/rest/api/2/issue/$key?fields=attachment" \
    | jq -c '[(.fields.attachment // [])[] | {id, filename, mimeType, size}]')"
  dir="$(attachments_dir "$key")"
  mkdir -p "$dir"
  out="[]"
  while IFS= read -r line; do
    [ -n "$line" ] || continue
    id="$(jq -r '.id' <<<"$line")"
    name="$(jq -r '.filename' <<<"$line")"
    mime="$(jq -r '.mimeType // ""' <<<"$line")"
    size="$(jq -r '.size // 0' <<<"$line")"
    case "$mime" in
      image/*|application/pdf) ;;
      *) info "attachments: skipping $name ($mime)"; continue ;;
    esac
    if [ "$size" -gt "$max" ]; then
      info "attachments: skipping $name (larger than 20 MB)"
      continue
    fi
    safe="$(printf '%s' "$name" | tr -c 'A-Za-z0-9._-' '_')"
    path="$dir/$id-$safe"
    [ -s "$path" ] || jira_download "/rest/api/3/attachment/content/$id" "$path"
    out="$(jq -c --argjson a "$line" --arg p "$path" '. + [$a + {path: $p} | del(.id)]' <<<"$out")"
  done < <(jq -c '.[]' <<<"$list")
  jq . <<<"$out"
}

cmd_transition() {
  local key="${1:-}" target="${2:-}" current list id
  require_key "$key"
  [ -n "$target" ] || die "usage: jira.sh transition <KEY> <STATUS>"
  current="$(jira_api GET "/rest/api/2/issue/$key?fields=status" | jq -r '.fields.status.name')"
  if [ "$(printf '%s' "$current" | tr '[:upper:]' '[:lower:]')" = "$(printf '%s' "$target" | tr '[:upper:]' '[:lower:]')" ]; then
    info "$key is already in '$current'"
    return 0
  fi
  list="$(jira_api GET "/rest/api/3/issue/$key/transitions")"
  id="$(jq -r --arg t "$target" '
      ($t | ascii_downcase) as $want
      | [.transitions[] | select((.name | ascii_downcase) == $want or ((.to.name // "") | ascii_downcase) == $want)]
      | .[0].id // empty' <<<"$list")"
  if [ -z "$id" ]; then
    die "no transition to '$target' from '$current' for $key (available: $(jq -r '[.transitions[] | "\(.name) -> \(.to.name)"] | join(", ")' <<<"$list"))"
  fi
  jira_api POST "/rest/api/3/issue/$key/transitions" "$(jq -cn --arg id "$id" '{transition: {id: $id}}')" >/dev/null
  info "$key: '$current' -> '$target'"
}

# md_to_wiki: the Markdown we write in the session -> Jira wiki markup.
md_to_wiki() {
  sed -E \
    -e 's/^```([A-Za-z0-9]+)[[:space:]]*$/{code:\1}/' \
    -e 's/^```[[:space:]]*$/{code}/' \
    -e 's/^### (.*)$/h3. \1/' \
    -e 's/^## (.*)$/h2. \1/' \
    -e 's/^# (.*)$/h1. \1/' \
    -e 's/^    - /** /' \
    -e 's/^  - /** /' \
    -e 's/^- /* /' \
    -e 's/\*\*([^*]+)\*\*/*\1*/g' \
    -e 's/`([^`]+)`/{{\1}}/g' \
    -e 's/\[([^]]+)\]\(([^)]+)\)/[\1|\2]/g'
}

cmd_comment() {
  local key="${1:-}" file="${2:-}" body resp id
  require_key "$key"
  [ -n "$file" ] && [ -f "$file" ] || die "usage: jira.sh comment <KEY> <file>"
  body="$(md_to_wiki < "$file")"
  [ -n "$body" ] || die "comment file is empty: $file"
  resp="$(jira_api POST "/rest/api/2/issue/$key/comment" "$(jq -cn --arg b "$body" '{body: $b}')")"
  id="$(jq -r '.id // empty' <<<"$resp")"
  [ -n "$id" ] || die "Jira did not return a comment id"
  printf '%s?focusedCommentId=%s\n' "$(ticket_url "$key")" "$id"
}

case "${1:-}" in
  list) shift; cmd_list "$@" ;;
  comment) shift; cmd_comment "$@" ;;
  get) shift; cmd_get "$@" ;;
  attachments) shift; cmd_attachments "$@" ;;
  transition) shift; cmd_transition "$@" ;;
  *) die "usage: jira.sh list | get <KEY> | attachments <KEY> | transition <KEY> <STATUS> | comment <KEY> <file>" ;;
esac

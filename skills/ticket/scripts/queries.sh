#!/usr/bin/env bash
# queries.sh check <file> [--datafix]        lint SQL against the investigation rules
# queries.sh save <KEY> <round> <file>       lint a query batch, enforce the round cap,
#                                            save it for the developer to run, log the round
# queries.sh datafix <KEY> <file>            lint a data-fix script and save it
#
# Rules for every query (SKILL.md, investigate mode):
#   no table or column aliases (a self-join may use a descriptive alias of 4+
#   characters if its header says "-- alias needed: <why>"); SELECT only; every
#   table schema-qualified (investigate.schema, default lite; information_schema
#   and pg_catalog allowed); no SELECT *; a LIMIT on every query; a header
#   comment "-- Q<n>. <what it checks>" naming the hypotheses (H1, H2...) it tests.
# Data-fix scripts instead need: a preview SELECT, BEGIN, the writes (UPDATE and
# DELETE with a WHERE), an "-- Expected rows: <n>" comment, a verification
# SELECT after the writes, and no COMMIT: The developer checks the count and commits.
#
# Prints {ok, statements, problems: [{query, problem}]}; exits 1 on problems.
# Saved files live in the ticket's local state folder; results never do.
set -euo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
. "$here/lib.sh"

lint() { # lint <file> <mode: investigate|datafix>
  local schema
  schema="$(cfg .investigate.schema)"; [ -n "$schema" ] || schema="lite"
  jq -Rs --arg mode "$2" --arg schema "$schema" '
    def kw: ["where","join","inner","left","right","full","cross","outer","on","using","group","order",
             "limit","offset","having","union","except","intersect","window","natural","lateral","set",
             "returning","for","fetch","values","select","from","and","or","not","is","in","between",
             "like","ilike","case","when","then","else","end","asc","desc","nulls"];
    # Literals and block comments out of the way; keep line comments for headers.
    gsub("(?s)/\\*.*?\\*/"; " ")
    | gsub("\u0027(?:[^\u0027]|\u0027\u0027)*\u0027"; "\u0027?\u0027")
    | [splits(";")]
    | map({comments: ([splits("\n")] | map(select(test("^\\s*--"))) | join("\n")),
           code: (gsub("--[^\n]*"; " ") | gsub("\\s+"; " ") | ascii_downcase | ltrimstr(" ") | rtrimstr(" "))})
    | map(select(.code != ""))
    | . as $stmts
    | [ range(0; length) as $i | $stmts[$i] as $s | ($i + 1) as $n
        | ($s.code
           | gsub("cast\\s*\\([^()]*\\)"; "cast()")
           | gsub("(extract|substring|trim|overlay)\\s*\\([^()]*\\)"; "fn()")
           | gsub("distinct\\s+from"; "distinct_from")) as $c
        | ([$c | scan("(?:with|,)\\s+([a-z_][a-z0-9_]*)\\s+as\\s*\\(") | .[0]]) as $ctes
        | ($c | gsub("(?:with|,)\\s+[a-z_][a-z0-9_]*\\s+as\\s*\\("; " cte(")) as $c2
        | ($s.comments | test("alias needed:"; "i")) as $alias_ok
        | ($c2 | test("^(select|with)\\b")) as $is_select
        | (
            # aliases
            ( if ($c2 | test("\\bas\\b")) then
                if $alias_ok then
                  [$c2 | scan("\\bas\\s+([a-z_][a-z0-9_]*)") | .[0] | select(length < 4)
                   | "alias \"\(.)\" is too short: use a full descriptive name"]
                else ["uses an alias (AS); write full schema-qualified names instead"] end
              else [] end),
            ( [$c2 | scan("\\b(?:from|join|update|into)\\s+([a-z_][a-z0-9_.]*)\\s+([a-z_][a-z0-9_]*)")
               | select((.[1] as $w | kw | index($w)) | not)
               | if $alias_ok then (select(.[1] | length < 4) | "alias \"\(.[1])\" for \(.[0]) is too short")
                 else "table \(.[0]) has an alias \"\(.[1])\"; use its full name" end] ),
            # schema
            ( [$c2 | scan("\\b(?:from|join|update|into)\\s+([^\\s(),]+)") | .[0]
               | select((startswith($schema + ".") or startswith("information_schema.") or startswith("pg_catalog.")) | not)
               | select(. as $t | $ctes | index($t) | not)
               | "table \(.) is not schema-qualified (\($schema).\(.))"] ),
            # select *
            ( if ($c2 | gsub("\\(\\s*\\*\\s*\\)"; "()") | test("select\\s+(distinct\\s+)?\\*|,\\s*\\*|[a-z0-9_]\\.\\*")) then
                ["uses SELECT *; name the columns the hypothesis needs"] else [] end ),
            ( if $mode == "investigate" then
                ( if $is_select then [] else ["is not a SELECT (investigation is read-only)"] end ),
                ( if ($c2 | test("\\b(insert|update|delete|merge|drop|alter|truncate|create|grant|revoke|copy|vacuum|begin|commit|rollback)\\b"))
                  then ["contains a write or transaction statement"] else [] end ),
                ( if $is_select and ($c2 | test("\\blimit\\s+[0-9]+") | not) then ["has no LIMIT"] else [] end ),
                ( if ($s.comments | test("^\\s*--\\s*Q[0-9]+\\.")) then [] else ["has no \"-- Q<n>.\" header comment"] end ),
                ( if ($s.comments | test("\\bH[0-9]+\\b")) then [] else ["header names no hypothesis (H1, H2...)"] end )
              else
                ( if ($c2 | test("^(drop|alter|truncate|create|grant|revoke|copy|vacuum)\\b")) then ["DDL or admin statements are not allowed in a data fix"] else [] end ),
                ( if ($c2 | test("^commit\\b")) then ["commits by itself; leave COMMIT to the developer after they check the row count"] else [] end ),
                ( if ($c2 | test("^(update|delete)\\b")) and ($c2 | test("\\bwhere\\b") | not) then ["UPDATE/DELETE without WHERE"] else [] end )
              end )
          ) | .[] | {query: $n, problem: .} ]
      + ( if $mode == "datafix" then
            ( [ $stmts[].code ] ) as $codes
            | ([range(0; $codes | length) | select($codes[.] | test("^(begin|start transaction)\\b"))] | first) as $b
            | ([range(0; $codes | length) | select($codes[.] | test("^(update|delete|insert)\\b"))]) as $w
            | [ (if ($codes[0] // "" | test("^(select|with)\\b")) then empty else {query: 1, problem: "a data fix starts with a preview SELECT of the affected rows"} end),
                (if $b == null then {query: 0, problem: "no BEGIN: the change must run inside a transaction"} else empty end),
                (if ($w | length) == 0 then {query: 0, problem: "no UPDATE/DELETE/INSERT: nothing to fix"} else empty end),
                (if $b != null and ($w | length) > 0 and ($w[0] < $b) then {query: ($w[0] + 1), problem: "a write runs before BEGIN"} else empty end),
                (if ($w | length) > 0 and ([range(($w | last) + 1; $codes | length) | select($codes[.] | test("^(select|with)\\b"))] | length) == 0
                 then {query: 0, problem: "no verification SELECT after the change"} else empty end),
                (if ($stmts | map(.comments) | join("\n") | test("expected rows?\\s*:\\s*[0-9]+"; "i")) then empty
                 else {query: 0, problem: "no \"-- Expected rows: <n>\" comment"} end) ]
          else [] end )
    | {ok: (length == 0), statements: ($stmts | length), problems: .}
  ' "$1"
}

check_or_die() { # check_or_die <file> <mode>
  local out
  out="$(lint "$1" "$2")" || die "could not lint $1"
  printf '%s\n' "$out"
  [ "$(jq -r .ok <<<"$out")" = true ] || { info "queries: fix these before handing the SQL to the developer"; exit 1; }
}

ticket_dir() { local d; d="$(wf_state_dir)/tickets/$1.d"; mkdir -p "$d"; echo "$d"; }

case "${1:-}" in
  check)
    [ $# -ge 2 ] || die "usage: queries.sh check <file> [--datafix]"
    [ -f "$2" ] || die "no such file: $2"
    mode=investigate; [ "${3:-}" != "--datafix" ] || mode=datafix
    check_or_die "$2" "$mode"
    ;;
  save)
    [ $# -eq 4 ] || die "usage: queries.sh save <KEY> <round> <file>"
    key="$2"; round="$3"; file="$4"
    require_key "$key"
    case "$round" in ''|*[!0-9]*) die "round must be a number" ;; esac
    [ -f "$file" ] || die "no such file: $file"
    max="$(cfg .investigate.maxQueryRounds)"; case "$max" in ''|*[!0-9]*) max=3 ;; esac
    f="$(ticket_state_file "$key")"
    last="$( [ -s "$f" ] && jq -r '.query_round // 0' "$f" || echo 0)"
    [ "$round" -le "$max" ] || die "$key: round $round is over investigate.maxQueryRounds ($max); write the report with what is known"
    [ "$round" -eq $((last + 1)) ] || [ "$round" -eq "$last" ] || die "$key: next query round is $((last + 1)), not $round"
    out="$(check_or_die "$file" investigate)" || { printf '%s\n' "$out"; exit 1; }
    dest="$(ticket_dir "$key")/queries-round-$round.sql"
    cp "$file" "$dest"
    n="$(jq -r .statements <<<"$out")"
    set_ticket_status "$key" waiting-queries "$(jq -cn --argjson r "$round" '{query_round: $r}')"
    "$here/log.sh" queries_requested "$key" "$(jq -cn --argjson r "$round" --argjson c "$n" '{round: $r, count: $c}')" || true
    jq -n --arg p "$dest" --argjson r "$round" --argjson c "$n" --argjson m "$max" '{saved: $p, round: $r, queries: $c, rounds_left: ($m - $r)}'
    ;;
  datafix)
    [ $# -eq 3 ] || die "usage: queries.sh datafix <KEY> <file>"
    key="$2"; file="$3"
    require_key "$key"
    [ -f "$file" ] || die "no such file: $file"
    check_or_die "$file" datafix >/dev/null
    dest="$(ticket_dir "$key")/datafix.sql"
    cp "$file" "$dest"
    jq -n --arg p "$dest" '{saved: $p}'
    ;;
  *) die "usage: queries.sh check <file> [--datafix] | save <KEY> <round> <file> | datafix <KEY> <file>" ;;
esac

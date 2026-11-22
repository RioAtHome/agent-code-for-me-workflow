#!/usr/bin/env bash
# report.sh [KEY]: one line per ticket: duration, verify rounds, questions,
# corrections, PRs and outcome (from the run log), plus token usage and model
# (from the Claude Code transcripts of sessions named "ticket <KEY>").
#   TOKENS = everything processed (input + cache writes + cache reads + output);
#   READ   = context re-read from the prompt cache (grows with turns x context);
#   OUT    = output, including thinking.
set -euo pipefail
. "$(cd "$(dirname "$0")" && pwd)/lib.sh"

only="${1:-}"
log="$(wf_state_dir)/runs.jsonl"
projects="${CLAUDE_PROJECTS_DIR:-$HOME/.claude/projects}"

# Claude Code keeps transcripts per working directory, with / and . turned into -.
project_dir() { printf '%s/%s\n' "$projects" "$(printf '%s' "$1" | sed 's#[/.]#-#g')"; }

usage="[]"
dirs="$(project_dir "$(worktree_root)")"
for a in $(repo_aliases); do dirs="$dirs"$'\n'"$(project_dir "$(repo_path "$a")")"; done
while IFS= read -r d; do
  [ -d "$d" ] || continue
  for f in "$d"/*.jsonl; do
    [ -f "$f" ] || continue
    row="$(jq -cs '
      ([.[] | (.customTitle // empty)] | last) as $title
      | (try (($title // "") | capture("^ticket (?<k>[A-Z][A-Z0-9_]*-[0-9]+)").k) catch null) as $key
      | select($key != null)
      | [.[] | select(.type == "assistant" and .message.usage)] as $a
      | {ticket: $key,
         turns: ($a | length),
         models: ([$a[].message.model] | unique),
         input: ([$a[].message.usage.input_tokens // 0] | add // 0),
         cache_write: ([$a[].message.usage.cache_creation_input_tokens // 0] | add // 0),
         cache_read: ([$a[].message.usage.cache_read_input_tokens // 0] | add // 0),
         output: ([$a[].message.usage.output_tokens // 0] | add // 0)}' "$f" 2>/dev/null || true)"
    [ -z "$row" ] || usage="$(jq -c --argjson r "$row" '. + [$r]' <<<"$usage")"
  done
done <<<"$dirs"

events="[]"
[ ! -s "$log" ] || events="$(jq -cs . "$log")"
if [ "$events" = "[]" ] && [ "$usage" = "[]" ]; then
  echo "no runs or ticket sessions found yet"
  exit 0
fi

jq -rn --argjson ev "$events" --argjson us "$usage" --arg only "$only" '
  def secs: fromdateiso8601;
  def dur($s): if $s == null then "-" elif $s < 3600 then "\($s / 60 | floor)m" else "\($s / 3600 | floor)h\(($s % 3600) / 60 | floor)m" end;
  def tok($n): if $n >= 1000000 then "\($n / 100000 | floor / 10)M" elif $n >= 1000 then "\($n / 1000 | floor)k" else "\($n)" end;
  def short($m): $m | sub("^claude-"; "") | sub("-[0-9]{8}$"; "");
  ([$ev[].ticket] + [$us[].ticket] | unique | map(select($only == "" or . == $only))) as $keys
  | (["TICKET", "MODE", "DECISION", "DURATION", "VERIFY", "QUESTIONS", "CORRECTIONS", "PRS", "OUTCOME", "TURNS", "TOKENS", "READ", "OUT", "MODEL"] | @tsv),
    ($keys[] as $k
      | [$ev[] | select(.ticket == $k)] as $e
      | [$us[] | select(.ticket == $k)] as $u
      | ([$e[] | select(.event == "started") | .ts | secs] | min) as $start
      | ([$e[] | select(.event == "finished") | .ts | secs] | max) as $end
      | ([$e[] | select(.event == "pr_outcome")] | last | .outcome?) as $pro
      | ([$e[] | select(.event == "finished")] | last | .outcome?) as $fin
      | ([$u[] | .input + .cache_write + .cache_read + .output] | add // 0) as $total
      | (if any($e[]; .event == "investigation_started") then "investigate" else "implement" end) as $mode
      | ([$e[] | select(.event == "decision")] | last | .outcome? // "-") as $decision
      | ([$e[] | select(.event == "started" or .event == "investigation_started") | .ts | secs] | min) as $start
      | [ $k, $mode, $decision,
          dur(if $start and $end then $end - $start else null end),
          ([$e[] | select(.event == "verify_round")] | length | tostring),
          ([$e[] | select(.event == "question")] | length | tostring),
          ([$e[] | select(.event == "correction")] | length | tostring),
          ([$e[] | select(.event == "pr_opened")] | length | tostring),
          ($pro // $fin // (if ($e | length) > 0 then "running" else "-" end)),
          ([$u[].turns] | add // 0 | tostring),
          (if ($u | length) > 0 then tok($total) else "-" end),
          (if ($u | length) > 0 then tok([$u[].cache_read] | add) else "-" end),
          (if ($u | length) > 0 then tok([$u[].output] | add) else "-" end),
          ([$u[].models[]] | unique | map(short(.)) | join(",") | if . == "" then "-" else . end)
        ] | @tsv)
' | column -t -s $'\t'

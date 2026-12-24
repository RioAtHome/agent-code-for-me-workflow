#!/usr/bin/env bash
# proc.sh start <KEY> <name> <command>   run <command> with bash, from the current
#                                         directory, in the background and detached;
#                                         output to <ticket tmp>/<name>.log
# proc.sh register <KEY> <name> <pid>     record a process started another way
#                                         (ci.sh records itself)
# proc.sh unregister <KEY> <name>         forget a record (the process is left alone)
# proc.sh stop <KEY> [name]               stop the ticket's recorded processes (or one)
# proc.sh list <KEY>                      JSON: recorded processes and whether alive
#
# Records live in the ticket state file under .procs.<name> = {pid, group,
# lstart}. `start` puts the command in its own process group, so stopping it
# also stops its children (npm -> node). Only recorded processes are ever
# signalled, never by name or port, and a pid whose start time no longer
# matches the record (reused by another program) is left alone.
set -euo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
. "$here/lib.sh"
need_cmd jq

valid_name() { printf '%s' "$1" | grep -Eq '^[A-Za-z0-9][A-Za-z0-9._-]*$' || die "bad process name '$1' (letters, digits, . _ -)"; }
started_at() { ps -o lstart= -p "$1" 2>/dev/null | sed 's/^ *//; s/ *$//'; }
group_alive() { [ -n "$(ps -A -o pgid= 2>/dev/null | tr -d ' ' | grep -x "$1" || true)" ]; }

# state_edit <KEY> <jq filter> [jq args...]: locked read-modify-write of the
# ticket state (two ci.sh runs may register at the same time).
state_edit() {
  local key="$1" filter="$2" f l i=0 rc=0
  shift 2
  f="$(ticket_state_file "$key")"
  mkdir -p "$(dirname "$f")"
  l="$f.lock"
  until mkdir "$l" 2>/dev/null; do
    i=$((i + 1))
    [ "$i" -lt 50 ] || { rm -rf "$l"; i=0; }   # stale lock from a killed writer
    sleep 0.1
  done
  [ -s "$f" ] || echo '{}' > "$f"
  jq "$@" "$filter" "$f" > "$f.tmp" && mv "$f.tmp" "$f" || rc=1
  rmdir "$l"
  return "$rc"
}

procs() { # procs <KEY>: the .procs object
  local f
  f="$(ticket_state_file "$1")"
  if [ -s "$f" ]; then jq -c '.procs // {}' "$f"; else echo '{}'; fi
}

# is_ours <pid> <lstart>: the recorded process, not a later one with its pid.
is_ours() { [ "$(started_at "$1")" = "$2" ]; }

cmd_start() {
  local key="$1" name="$2" cmd="$3" rec pid tmp log
  require_key "$key"; valid_name "$name"
  rec="$(procs "$key" | jq -c --arg n "$name" '.[$n] // empty')"
  if [ -n "$rec" ]; then
    pid="$(jq -r .pid <<<"$rec")"
    is_ours "$pid" "$(jq -r .lstart <<<"$rec")" && die "$name is already running (pid $pid); stop it first: proc.sh stop $key $name"
  fi
  tmp="$(ticket_tmp_dir "$key")"
  mkdir -p "$tmp"
  log="$tmp/$name.log"
  set -m   # own process group, so stop reaches its children too
  nohup bash -c "$cmd" > "$log" 2>&1 < /dev/null &
  pid=$!
  set +m
  state_edit "$key" '.procs[$n] = {pid: $p, group: true, lstart: $s}' \
    --arg n "$name" --argjson p "$pid" --arg s "$(started_at "$pid")"
  echo "$name: pid $pid, log $log"
}

cmd_register() {
  local key="$1" name="$2" pid="$3"
  require_key "$key"; valid_name "$name"
  case "$pid" in ''|*[!0-9]*) die "not a pid: $pid" ;; esac
  kill -0 "$pid" 2>/dev/null || die "no process $pid"
  state_edit "$key" '.procs[$n] = {pid: $p, group: false, lstart: $s}' \
    --arg n "$name" --argjson p "$pid" --arg s "$(started_at "$pid")"
}

cmd_unregister() {
  require_key "$1"
  state_edit "$1" 'del(.procs[$n])' --arg n "$2"
}

# stop_one <pid> <group> <lstart>: TERM, then KILL after WF_STOP_WAIT seconds.
# Prints what happened.
stop_one() {
  local pid="$1" group="$2" lstart="$3" target i waits
  if [ "$group" = true ]; then
    # A live pid must still be ours. A dead leader's group can't be reused
    # while any member lives, so members left behind are still ours.
    if kill -0 "$pid" 2>/dev/null; then is_ours "$pid" "$lstart" || { echo "pid reused, left alone"; return; }
    elif ! group_alive "$pid"; then echo "already stopped"; return; fi
    target="-$pid"
  else
    kill -0 "$pid" 2>/dev/null || { echo "already stopped"; return; }
    is_ours "$pid" "$lstart" || { echo "pid reused, left alone"; return; }
    target="$pid"
  fi
  kill -TERM -- "$target" 2>/dev/null || true
  waits=$(( ${WF_STOP_WAIT:-5} * 10 ))
  for ((i = 0; i < waits; i++)); do
    if [ "$group" = true ]; then group_alive "$pid" || { echo "stopped"; return; }
    else kill -0 "$pid" 2>/dev/null || { echo "stopped"; return; }; fi
    sleep 0.1
  done
  kill -KILL -- "$target" 2>/dev/null || true
  echo "killed (did not stop on TERM)"
}

cmd_stop() {
  local key="$1" only="${2:-}" all name rec
  require_key "$key"
  all="$(procs "$key")"
  for name in $(jq -r 'keys[]' <<<"$all"); do
    [ -z "$only" ] || [ "$name" = "$only" ] || continue
    rec="$(jq -c --arg n "$name" '.[$n]' <<<"$all")"
    echo "$name: $(stop_one "$(jq -r .pid <<<"$rec")" "$(jq -r .group <<<"$rec")" "$(jq -r .lstart <<<"$rec")")"
    state_edit "$key" 'del(.procs[$n])' --arg n "$name"
  done
}

cmd_list() {
  local key="$1" all name rec pid out="[]" alive
  require_key "$key"
  all="$(procs "$key")"
  for name in $(jq -r 'keys[]' <<<"$all"); do
    rec="$(jq -c --arg n "$name" '.[$n]' <<<"$all")"
    pid="$(jq -r .pid <<<"$rec")"
    alive=false; is_ours "$pid" "$(jq -r .lstart <<<"$rec")" && alive=true
    out="$(jq -c --arg n "$name" --argjson r "$rec" --argjson a "$alive" '. + [{name: $n, pid: $r.pid, alive: $a}]' <<<"$out")"
  done
  jq . <<<"$out"
}

case "${1:-}" in
  start) [ $# -eq 4 ] || die "usage: proc.sh start <KEY> <name> <command>"; cmd_start "$2" "$3" "$4" ;;
  register) [ $# -eq 4 ] || die "usage: proc.sh register <KEY> <name> <pid>"; cmd_register "$2" "$3" "$4" ;;
  unregister) [ $# -eq 3 ] || die "usage: proc.sh unregister <KEY> <name>"; cmd_unregister "$2" "$3" ;;
  stop) [ $# -ge 2 ] && [ $# -le 3 ] || die "usage: proc.sh stop <KEY> [name]"; cmd_stop "$2" "${3:-}" ;;
  list) [ $# -eq 2 ] || die "usage: proc.sh list <KEY>"; cmd_list "$2" ;;
  *) die "usage: proc.sh start|register|unregister|stop|list" ;;
esac

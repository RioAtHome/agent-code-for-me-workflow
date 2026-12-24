#!/usr/bin/env bash
# worktree.sh create <KEY> <alias> [alias...]   one worktree per repo for the ticket
# worktree.sh path   <KEY> <alias>              print the ticket's worktree for a repo
# worktree.sh remove <KEY>                      remove the ticket's worktrees and its PR
#                                               review files (only if nothing is
#                                               uncommitted or unpushed)
# worktree.sh list                              JSON: every ticket worktree and its state
# worktree.sh tmp    <KEY>                      create and print the ticket's temp folder
#                                               (<worktreeRoot>/_tmp/<KEY>; cleanup.sh
#                                               deletes it)
# worktree.sh ref <alias> [alias...]            read-only reference copy per repo at
#                                               <worktreeRoot>/_ref/<repo-folder>, detached
#                                               at origin/<defaultBase> (what production
#                                               runs), refreshed on every call
#
# Worktrees live at <worktreeRoot>/<KEY>/<repo-folder>. The main checkouts
# (repos.<alias>.path) are only used as the git source: never switched, never
# required to be clean. On create: the branch is cut from origin/<base> (the
# ticket's resolved base), or the existing local/remote branch is used; then
# repos.<alias>.copyFiles are copied from the main checkout and
# repos.<alias>.setup commands run once. Rerunning create is a no-op.
set -euo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
. "$here/lib.sh"
need_cmd git

under_root() { case "$1" in "$(worktree_root)"/*) return 0 ;; *) return 1 ;; esac; }
is_worktree() { under_root "$1" && [ ! -L "$1" ] && [ -e "$1/.git" ]; }

setup_done() { # setup_done <KEY> <alias>
  local f
  f="$(ticket_state_file "$1")"
  [ -s "$f" ] && [ "$(jq -r --arg a "$2" '.setup[$a] // false' "$f")" = true ]
}

mark_setup_done() {
  local f
  f="$(ticket_state_file "$1")"
  mkdir -p "$(dirname "$f")"
  [ -s "$f" ] || echo '{}' > "$f"
  jq --arg a "$2" '.setup[$a] = true' "$f" > "$f.tmp" && mv "$f.tmp" "$f"
}

# A branch can be checked out in only one worktree; refuse clearly if it is
# checked out somewhere else (e.g. The developer's own checkout).
checked_out_at() { # checked_out_at <main> <branch>: prints the path, if any
  git -C "$1" worktree list --porcelain \
    | awk -v b="refs/heads/$2" '/^worktree /{p=substr($0,10)} $0=="branch "b{print p}'
}

cmd_create() {
  local key="$1"; shift
  [ $# -ge 1 ] || die "usage: worktree.sh create <KEY> <alias> [alias...]"
  require_key "$key"
  local branch base a main wt elsewhere aliases="" plan="" act f cmd line
  branch="$(branch_name "$key")"
  base="$(ticket_base "$key")"
  [ "$branch" != "$base" ] || die "ticket branch '$branch' is the base branch"
  for a in "$@"; do case " $aliases " in *" $a "*) ;; *) aliases="$aliases $a" ;; esac; done

  # Pass 1: check every repo before creating anything.
  for a in $aliases; do
    main="$(repo_path "$a")"
    wt="$(ticket_worktree_path "$key" "$a")"
    is_git_repo "$main" || die "$a: not a git repository: $main"
    if is_worktree "$wt"; then
      act="exists"
    else
      # A sibling link (see below) gives way to a real worktree.
      [ ! -e "$wt" ] || [ -L "$wt" ] || die "$a: $wt exists but is not a worktree; move it away"
      git -C "$main" fetch --quiet --prune origin || die "$a: git fetch failed in $main"
      git -C "$main" show-ref --verify --quiet "refs/remotes/origin/$base" \
        || die "$key: base $base not found in $(basename "$main")"
      if git -C "$main" show-ref --verify --quiet "refs/heads/$branch"; then
        elsewhere="$(checked_out_at "$main" "$branch")"
        [ -z "$elsewhere" ] || die "$a: branch $branch is checked out at $elsewhere; switch that checkout to another branch first"
        act="local"
      elif git -C "$main" show-ref --verify --quiet "refs/remotes/origin/$branch"; then
        act="remote"
      else
        act="create"
      fi
    fi
    plan="$plan$a $act"$'\n'
  done

  # Pass 2: create, copy files, set up.
  while read -r a act; do
    [ -n "$a" ] || continue
    main="$(repo_path "$a")"
    wt="$(ticket_worktree_path "$key" "$a")"
    mkdir -p "$(dirname "$wt")"
    [ "$act" = exists ] || [ ! -L "$wt" ] || rm "$wt"
    case "$act" in
      exists) echo "$a: worktree exists at $wt" ;;
      local)
        git -C "$main" worktree add --quiet "$wt" "$branch" >&2 || die "$a: git worktree add failed"
        echo "$a: worktree on existing branch $branch at $wt" ;;
      remote)
        git -C "$main" worktree add --quiet --track -b "$branch" "$wt" "origin/$branch" >&2 || die "$a: git worktree add failed"
        echo "$a: worktree tracking origin/$branch at $wt" ;;
      create)
        git -C "$main" worktree add --quiet --no-track -b "$branch" "$wt" "origin/$base" >&2 || die "$a: git worktree add failed"
        echo "$a: worktree with new branch $branch from origin/$base at $wt" ;;
    esac
    # Gitignored files the app needs (e.g. .env); copied only if missing.
    while IFS= read -r f; do
      [ -n "$f" ] || continue
      if [ -e "$wt/$f" ]; then continue; fi
      if [ -e "$main/$f" ]; then
        mkdir -p "$(dirname "$wt/$f")"
        cp -R "$main/$f" "$wt/$f"
        info "$a: copied $f"
      else
        info "$a: copyFiles: $f not found in $main, skipped"
      fi
    done < <(jq -r --arg a "$a" '.repos[$a].copyFiles // [] | .[]' "$WF_CONFIG")
    # One-time setup (e.g. npm ci). npm's per-user cache is shared by every
    # worktree; prefer-offline makes repeat installs use it.
    if ! setup_done "$key" "$a"; then
      while IFS= read -r cmd; do
        [ -n "$cmd" ] || continue
        info "$a: setup: $cmd"
        (cd "$wt" && npm_config_prefer_offline=true npm_config_audit=false npm_config_fund=false \
          bash -c ". '$here/node-env.sh' && $cmd") >&2 || die "$a: setup command failed in $wt: $cmd"
      done < <(jq -r --arg a "$a" '.repos[$a].setup // [] | .[]' "$WF_CONFIG")
      mark_setup_done "$key" "$a"
    fi
  done <<<"$plan"
  # Repos this ticket doesn't touch are linked to their main checkouts, so
  # sibling references (file:../manara-interface, ../manara-backend) resolve
  # as they do in the developer's layout. Nothing is ever written through these links.
  for a in $(repo_aliases); do
    case " $aliases " in *" $a "*) continue ;; esac
    main="$(repo_path "$a")"
    wt="$(ticket_worktree_path "$key" "$a")"
    is_git_repo "$main" || continue
    [ -e "$wt" ] || [ -L "$wt" ] || { ln -s "$main" "$wt"; info "$a: linked $wt -> $main (not part of this ticket)"; }
  done
  line="$(printf '%s' "$aliases" | jq -Rc 'split(" ") | map(select(. != ""))')"
  f="$(ticket_state_file "$key")"
  jq --argjson r "$line" '.repos = ((.repos // []) + $r | unique)' "$f" > "$f.tmp" && mv "$f.tmp" "$f"
}

# unpushed <wt>: commits on HEAD that are on no remote branch.
unpushed() { git -C "$1" rev-list --count HEAD --not --remotes; }

cmd_remove() {
  local key="$1" a wt main problems="" n f
  require_key "$key"
  for a in $(repo_aliases); do
    wt="$(ticket_worktree_path "$key" "$a")"
    is_worktree "$wt" || continue
    [ -z "$(git -C "$wt" status --porcelain)" ] || problems="$problems $(basename "$wt"): uncommitted changes;"
    n="$(unpushed "$wt")"
    [ "$n" = 0 ] || problems="$problems $(basename "$wt"): $n unpushed commit(s);"
  done
  [ -z "$problems" ] || die "$key: keeping worktrees:$problems"
  for a in $(repo_aliases); do
    wt="$(ticket_worktree_path "$key" "$a")"
    is_worktree "$wt" || continue
    main="$(repo_path "$a")"
    git -C "$main" worktree remove "$wt" || die "$a: git worktree remove failed for $wt"
    echo "$a: removed $wt"
  done
  # A re-created worktree needs its setup (npm ci) again.
  f="$(ticket_state_file "$key")"
  if [ -s "$f" ]; then jq 'del(.setup)' "$f" > "$f.tmp" && mv "$f.tmp" "$f"; fi
  # Sibling links point at main checkouts: remove the links only.
  find "$(worktree_root)/$key" -maxdepth 1 -type l -exec rm {} \; 2>/dev/null || true
  rmdir "$(worktree_root)/$key" 2>/dev/null || true
  # The PR reviewer's inputs (pr-review.sh); regenerated on the next review.
  rm -rf "$(worktree_root)/_pr-review/$key"
}

cmd_list() {
  local root d key a wt out="[]" dirty n br
  root="$(worktree_root)"
  for d in "$root"/*; do
    [ -d "$d" ] || continue
    key="$(basename "$d")"
    valid_key "$key" || continue
    for a in $(repo_aliases); do
      wt="$(ticket_worktree_path "$key" "$a")"
      is_worktree "$wt" || continue
      dirty=false; [ -z "$(git -C "$wt" status --porcelain)" ] || dirty=true
      n="$(unpushed "$wt")"
      br="$(git -C "$wt" symbolic-ref --quiet --short HEAD || echo detached)"
      out="$(jq -c --arg k "$key" --arg a "$a" --arg p "$wt" --arg b "$br" --argjson dt "$dirty" --argjson u "$n" \
        '. + [{ticket: $k, repo: $a, path: $p, branch: $b, dirty: $dt, unpushed: $u}]' <<<"$out")"
    done
  done
  jq . <<<"$out"
}

# cmd_ref <alias>...: for investigations. Detached (no branch), so it never
# blocks a checkout; never edited, so refreshing it with a hard reset is safe.
cmd_ref() {
  local a main ref base out=""
  base="$(default_base)"
  for a in "$@"; do
    main="$(repo_path "$a")"
    is_git_repo "$main" || die "$a: not a git repository: $main"
    ref="$(worktree_root)/_ref/$(basename "$main")"
    git -C "$main" fetch --quiet origin "+refs/heads/$base:refs/remotes/origin/$base" \
      || die "$a: could not fetch origin/$base"
    if [ -e "$ref/.git" ]; then
      git -C "$ref" checkout --quiet --detach "origin/$base" 2>/dev/null \
        || git -C "$ref" reset --quiet --hard "origin/$base" \
        || die "$a: could not refresh $ref"
      git -C "$ref" reset --quiet --hard "origin/$base"
    else
      mkdir -p "$(dirname "$ref")"
      git -C "$main" worktree add --quiet --detach "$ref" "origin/$base" >&2 || die "$a: could not create $ref"
    fi
    info "$a: $ref at origin/$base ($(git -C "$ref" rev-parse --short HEAD))"
    out="$out$a $ref"$'\n'
  done
  printf '%s' "$out" | jq -Rn '[inputs | select(. != "") | split(" ") | {repo: .[0], path: .[1]}]'
}

case "${1:-}" in
  ref) shift; [ $# -ge 1 ] || die "usage: worktree.sh ref <alias> [alias...]"; cmd_ref "$@" ;;
  create) shift; [ $# -ge 1 ] || die "usage: worktree.sh create <KEY> <alias> [alias...]"; k="$1"; shift; cmd_create "$k" "$@" ;;
  path) [ $# -eq 3 ] || die "usage: worktree.sh path <KEY> <alias>"; require_key "$2"; ticket_worktree_path "$2" "$3" ;;
  remove) [ $# -eq 2 ] || die "usage: worktree.sh remove <KEY>"; cmd_remove "$2" ;;
  list) cmd_list ;;
  tmp) [ $# -eq 2 ] || die "usage: worktree.sh tmp <KEY>"; require_key "$2"; mkdir -p "$(ticket_tmp_dir "$2")"; ticket_tmp_dir "$2" ;;
  *) die "usage: worktree.sh create|path|remove|list|ref|tmp" ;;
esac

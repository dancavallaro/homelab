#!/bin/bash
# Sets an Orca worktree aside and brings it back: its uncommitted changes, its branch, its Claude
# Code sessions and its Orca metadata.
set -euo pipefail

ARCHIVE_DIR=${ORCA_ARCHIVE_DIR:-$HOME/worktree-archive}
# Orca puts its CLI on PATH only in its own terminals.
PATH=$PATH:$HOME/.config/orca/cli/bin
CLAUDE_DIR=${CLAUDE_CONFIG_DIR:-$HOME/.claude}

usage() {
  cat <<'EOF'
Usage:
  orca-archive save [--note TEXT] [--keep-worktree] <worktree>
  orca-archive list
  orca-archive show <archive>
  orca-archive restore [--name NAME] [--branch BRANCH] <archive>
  orca-archive drop <archive>

save     Commits the worktree's uncommitted and untracked changes to refs/archive/<id>, off
         the branch, moves its Claude Code sessions into the archive, then removes the
         worktree from Orca and git. The branch stays. Gitignored files aren't saved.
         <worktree> is a path, or a folder name under ~/orca/workspaces/<repo>/.
         --keep-worktree copies the sessions and leaves the worktree in place.
restore  Recreates the worktree on its branch with the changes uncommitted, puts its
         sessions back for `claude --resume`, and restores its Orca comment and links.
         --name picks another worktree name; --branch restores onto a new branch.
drop     Deletes an archive and its ref.

<archive> is an id from `list`, or a worktree name for its newest archive.
Archives live in $ORCA_ARCHIVE_DIR, by default ~/worktree-archive.
EOF
}

die() { echo "orca-archive: $*" >&2; exit 1; }
warn() { echo "orca-archive: $*" >&2; }
have_orca() { command -v orca >/dev/null; }

# Claude Code keeps a directory's sessions in projects/ under the path with every
# non-alphanumeric character replaced by a dash.
project_dir() { echo "$CLAUDE_DIR/projects/${1//[^a-zA-Z0-9]/-}"; }

resolve_worktree() {
  local arg=$1 matches
  if [[ -d $arg ]]; then
    realpath "$arg"
    return
  fi
  shopt -s nullglob
  matches=("$HOME"/orca/workspaces/*/"$arg")
  shopt -u nullglob
  case ${#matches[@]} in
    0) die "no worktree named $arg" ;;
    1) realpath "${matches[0]}" ;;
    *) die "$arg is ambiguous: ${matches[*]}" ;;
  esac
}

resolve_archive() {
  local arg=$1 latest
  if [[ -f $ARCHIVE_DIR/$arg/manifest.json ]]; then
    echo "$ARCHIVE_DIR/$arg"
    return
  fi
  # Ids are <name>.<UTC timestamp>, so the last match in sort order is the newest.
  latest=$(find "$ARCHIVE_DIR" -mindepth 1 -maxdepth 1 -type d -name "$arg.*" 2>/dev/null | sort | tail -n 1)
  [[ -n $latest ]] || die "no archive $arg in $ARCHIVE_DIR"
  echo "$latest"
}

claude_pids_in() {
  local dir=$1 p cwd
  for p in /proc/[0-9]*; do
    [[ $(cat "$p/comm" 2>/dev/null) == claude ]] || continue
    cwd=$(readlink "$p/cwd" 2>/dev/null) || continue
    if [[ $cwd/ == "$dir"/* ]]; then echo "${p#/proc/}"; fi
  done
}

# One JSON line per session, streamed so a large transcript isn't loaded whole.
summarize_session() {
  local file=$1 id
  id=$(basename "$file" .jsonl)
  jq -cn --arg id "$id" '
    reduce inputs as $e ({id: $id};
      .started = (.started // $e.timestamp)
      | .updated = ($e.timestamp // .updated)
      | if $e.type == "custom-title" then .customTitle = ($e.customTitle // $e.title)
        elif $e.type == "ai-title" then .aiTitle = $e.aiTitle
        elif .firstPrompt == null and $e.type == "user" and ($e.isMeta | not)
          and ($e.message.content | type) == "string"
        then .firstPrompt = $e.message.content
        else . end)
    | {id, started, updated, title: (.customTitle // .aiTitle),
       firstPrompt: ((.firstPrompt // "") | gsub("\\s+"; " ") | .[:200])}
  ' <"$file" 2>/dev/null || jq -cn --arg id "$id" '{id: $id}'
}

write_readme() {
  local dest=$1
  jq -r '
    "# \(.name)\n",
    "Archived \(.archivedAt) from `\(.path)`.\n",
    (if .note != "" then "\(.note)\n" else empty end),
    "- Branch: `\(.branch // "(detached)")` at `\(.head)`",
    "- Uncommitted changes: \(if .dirty then "`\(.ref)` (also `changes.patch`)" else "none" end)",
    (if (.orca.comment // "") != "" then "- Orca comment: \(.orca.comment)" else empty end),
    (if (.orca.linkedItems // []) != [] then "- Links: \([.orca.linkedItems[] | .url? // empty] | join(", "))" else empty end),
    "",
    "Restore with `orca-archive restore \(.id)`.\n",
    "## Sessions\n",
    (if .sessions == [] then "None." else
      (.sessions[] | "- **\(.title // "(untitled)")** (`\(.id)`), \(.started // "?") to \(.updated // "?")\n  > \(.firstPrompt // "")") end),
    (if .ignored != [] then "\n## Not saved (gitignored)\n", (.ignored[] | "- `\(.)`") else empty end)
  ' "$dest/manifest.json" >"$dest/README.md"
}

cmd_save() {
  local note="" keep=false
  while [[ $# -gt 0 ]]; do
    case $1 in
      --note) note=${2:?--note needs text}; shift 2 ;;
      --keep-worktree) keep=true; shift ;;
      -h|--help) usage; exit 0 ;;
      -*) die "unknown option $1" ;;
      *) break ;;
    esac
  done
  [[ $# -eq 1 ]] || die "save takes one worktree"

  local wt name common repo head branch upstream id dest ref snap tree pids proj orca_json
  wt=$(resolve_worktree "$1")
  name=$(basename "$wt")
  [[ $(git -C "$wt" rev-parse --show-toplevel 2>/dev/null) == "$wt" ]] || die "$wt isn't a git worktree root"
  common=$(git -C "$wt" rev-parse --path-format=absolute --git-common-dir)
  [[ $(git -C "$wt" rev-parse --path-format=absolute --git-dir) != "$common" ]] \
    || die "$wt is the repo's main worktree"
  repo=$(dirname "$common")

  if ! $keep && [[ $PWD/ == "$wt"/* ]]; then
    die "run this from outside $wt: removing it closes its terminals"
  fi
  pids=$(claude_pids_in "$wt")
  [[ -z $pids ]] || die "Claude is still running in $wt (pid $(echo $pids)); exit those sessions first"

  head=$(git -C "$wt" rev-parse --verify HEAD)
  branch=$(git -C "$wt" symbolic-ref -q --short HEAD || true)
  upstream=$(git -C "$wt" rev-parse --abbrev-ref --symbolic-full-name '@{upstream}' 2>/dev/null || true)
  id="$name.$(date -u +%Y%m%d-%H%M%S)"
  dest=$ARCHIVE_DIR/$id
  ref=refs/archive/$id
  [[ ! -e $dest ]] || die "$dest already exists"

  # Snapshot through a copy of the index, so neither the branch nor the staging area changes.
  tmp=$(mktemp -d)
  trap 'rm -rf "${tmp:-}"' EXIT
  local index
  index=$(git -C "$wt" rev-parse --path-format=absolute --git-path index)
  if [[ -f $index ]]; then cp "$index" "$tmp/index"; fi
  GIT_INDEX_FILE=$tmp/index git -C "$wt" add -A
  tree=$(GIT_INDEX_FILE=$tmp/index git -C "$wt" write-tree)
  local dirty=false
  snap=$head
  if [[ $tree != $(git -C "$wt" rev-parse "HEAD^{tree}") ]]; then
    dirty=true
    snap=$(git -C "$wt" commit-tree "$tree" -p "$head" -m "Uncommitted changes in $name, archived")
  fi

  mkdir -p "$dest"
  git -C "$wt" update-ref "$ref" "$snap"
  if $dirty; then git -C "$wt" diff --binary "$head" "$snap" >"$dest/changes.patch"; fi

  orca_json=null
  if have_orca; then
    orca_json=$(orca worktree show --worktree "path:$wt" --json 2>/dev/null | jq -c '.result.worktree // null') \
      || orca_json=null
    [[ -n $orca_json ]] || orca_json=null
  fi

  proj=$(project_dir "$wt")
  : >"$tmp/sessions"
  if [[ -d $proj ]]; then
    cp -a "$proj" "$dest/claude-project"
    local f sid
    for f in "$proj"/*.jsonl; do
      [[ -e $f ]] || continue
      summarize_session "$f" >>"$tmp/sessions"
      sid=$(basename "$f" .jsonl)
      if [[ -d $CLAUDE_DIR/file-history/$sid ]]; then
        mkdir -p "$dest/file-history"
        cp -a "$CLAUDE_DIR/file-history/$sid" "$dest/file-history/"
      fi
    done
  fi

  git -C "$wt" status --porcelain --ignored=matching | sed -n 's/^!! //p' >"$tmp/ignored"

  jq -n \
    --arg id "$id" --arg name "$name" --arg path "$wt" --arg repo "$repo" \
    --arg branch "$branch" --arg upstream "$upstream" --arg head "$head" \
    --arg ref "$ref" --arg snapshot "$snap" --argjson dirty "$dirty" \
    --arg archivedAt "$(date -u +%Y-%m-%dT%H:%M:%SZ)" --arg note "$note" \
    --argjson orca "$orca_json" \
    --slurpfile sessions "$tmp/sessions" \
    --rawfile ignored "$tmp/ignored" '
    {version: 1, id: $id, name: $name, path: $path, repo: $repo,
     branch: (if $branch == "" then null else $branch end),
     upstream: (if $upstream == "" then null else $upstream end),
     head: $head, ref: $ref, snapshot: $snapshot, dirty: $dirty,
     archivedAt: $archivedAt, note: $note, orca: $orca,
     sessions: ($sessions | sort_by(.started // "")),
     ignored: ($ignored | split("\n") | map(select(. != "")))}' >"$dest/manifest.json"
  write_readme "$dest"

  echo "Archived $wt as $id"
  echo "  changes:  $(if $dirty; then echo "$ref"; else echo none; fi)"
  echo "  sessions: $(wc -l <"$tmp/sessions")"
  if [[ -s $tmp/ignored ]]; then
    echo "  not saved (gitignored): $(paste -sd ' ' "$tmp/ignored")"
  fi

  $keep && return
  if ! { have_orca && orca worktree rm --worktree "path:$wt" --force --json >/dev/null; }; then
    have_orca && warn "orca worktree rm failed; removing with git instead"
    git -C "$repo" worktree remove --force "$wt"
  fi
  if [[ -d $proj ]]; then rm -rf "$proj"; fi
  echo "Removed $wt; its branch ${branch:-(detached)} stays."
}

cmd_list() {
  shopt -s nullglob
  local manifests=("$ARCHIVE_DIR"/*/manifest.json)
  shopt -u nullglob
  if [[ ${#manifests[@]} -eq 0 ]]; then
    echo "No archives in $ARCHIVE_DIR"
    return
  fi
  jq -rs '
    (["ARCHIVE", "BRANCH", "CHANGES", "SESSIONS", "NOTE"] | @tsv),
    (sort_by(.archivedAt) | reverse | .[]
      | [.id, (.branch // "(detached)"), (if .dirty then "yes" else "no" end),
         (.sessions | length | tostring),
         ((if .restoredAt then "[restored] " else "" end) + .note)] | @tsv)
  ' "${manifests[@]}" | awk -F'\t' '
    { for (i = 1; i <= NF; i++) { cell[NR, i] = $i; if (length($i) > w[i]) w[i] = length($i) } n = NF }
    END { for (r = 1; r <= NR; r++) { line = ""
            for (i = 1; i <= n; i++) line = line sprintf(i < n ? "%-" w[i] + 2 "s" : "%s", cell[r, i])
            print line } }'
}

cmd_show() {
  [[ $# -eq 1 ]] || die "show takes one archive"
  cat "$(resolve_archive "$1")/README.md"
}

cmd_restore() {
  local new_name="" new_branch=""
  while [[ $# -gt 0 ]]; do
    case $1 in
      --name) new_name=${2:?--name needs a name}; shift 2 ;;
      --branch) new_branch=${2:?--branch needs a name}; shift 2 ;;
      -h|--help) usage; exit 0 ;;
      -*) die "unknown option $1" ;;
      *) break ;;
    esac
  done
  [[ $# -eq 1 ]] || die "restore takes one archive"

  local src m id repo head snap name branch path cur
  src=$(resolve_archive "$1")
  m=$src/manifest.json
  id=$(jq -r .id "$m")
  repo=$(jq -r .repo "$m")
  head=$(jq -r .head "$m")
  name=${new_name:-$(jq -r .name "$m")}
  branch=${new_branch:-$(jq -r '.branch // empty' "$m")}
  [[ -n $branch ]] || die "$id was on a detached HEAD; pass --branch"

  git -C "$repo" cat-file -e "$head^{commit}" 2>/dev/null || die "commit $head is gone from $repo"
  snap=$(git -C "$repo" rev-parse -q --verify "$(jq -r .ref "$m")^{commit}" || true)
  if [[ -z $snap ]] && jq -e .dirty "$m" >/dev/null && [[ ! -f $src/changes.patch ]]; then
    die "both $(jq -r .ref "$m") and changes.patch are missing"
  fi

  if git -C "$repo" show-ref -q --verify "refs/heads/$branch"; then
    if [[ -n $new_branch ]]; then
      die "branch $branch already exists"
    elif [[ $(git -C "$repo" rev-parse "refs/heads/$branch") != "$head" ]]; then
      die "$branch has moved since it was archived; pass --branch to restore onto a new branch"
    fi
  fi
  local wt_root
  wt_root=$(dirname "$(jq -r .path "$m")")
  [[ ! -e $wt_root/$name ]] || die "$wt_root/$name already exists; pass --name"

  if have_orca; then
    path=$(orca worktree create --repo "path:$repo" --name "$name" --branch "$branch" \
        --base-branch "$head" --setup skip --no-parent --json | jq -r '.result.worktree.path')
    [[ -d $path ]] || die "orca worktree create didn't return a worktree"
    # Orca makes a fresh branch, with a numeric suffix if the name is taken.
    cur=$(git -C "$path" branch --show-current)
    if [[ $cur != "$branch" ]]; then
      if git -C "$path" show-ref -q --verify "refs/heads/$branch"; then
        git -C "$path" switch -q "$branch"
        git -C "$path" branch -q -d "$cur"
      else
        git -C "$path" branch -m "$cur" "$branch"
      fi
    fi
  else
    path=$wt_root/$name
    if git -C "$repo" show-ref -q --verify "refs/heads/$branch"; then
      git -C "$repo" worktree add -q "$path" "$branch"
    else
      git -C "$repo" worktree add -q -b "$branch" "$path" "$head"
    fi
  fi
  [[ $(git -C "$path" rev-parse HEAD) == "$head" ]] || die "$path isn't at $head"

  local upstream
  upstream=$(jq -r '.upstream // empty' "$m")
  if [[ -n $upstream && -z $new_branch ]]; then
    git -C "$path" branch -q --set-upstream-to "$upstream" 2>/dev/null \
      || warn "upstream $upstream is gone; not tracking it"
  fi

  if jq -e .dirty "$m" >/dev/null; then
    if [[ -n $snap ]]; then
      git -C "$path" diff --binary "$head" "$snap" | git -C "$path" apply --whitespace=nowarn
    else
      git -C "$path" apply --whitespace=nowarn "$src/changes.patch"
    fi
  fi

  local proj
  proj=$(project_dir "$path")
  if [[ -d $src/claude-project ]]; then
    mkdir -p "$proj"
    cp -a -n "$src/claude-project/." "$proj/"
  fi
  if [[ -d $src/file-history ]]; then
    mkdir -p "$CLAUDE_DIR/file-history"
    cp -a -n "$src/file-history/." "$CLAUDE_DIR/file-history/"
  fi

  if have_orca && jq -e '.orca != null' "$m" >/dev/null; then
    local sel=path:$path display comment status pr url
    display=$(jq -r '.orca.displayName // empty' "$m")
    comment=$(jq -r '.orca.comment // empty' "$m")
    status=$(jq -r '.orca.workspaceStatus // empty' "$m")
    pr=$(jq -r '.orca.linkedPR | numbers? // .number? // empty' "$m")
    local args=()
    if [[ -n $display && -z $new_name ]]; then args+=(--display-name "$display"); fi
    if [[ -n $comment ]]; then args+=(--comment "$comment"); fi
    if [[ -n $status ]]; then args+=(--workspace-status "$status"); fi
    if [[ ${#args[@]} -gt 0 ]]; then
      orca worktree set --worktree "$sel" "${args[@]}" --json >/dev/null || warn "couldn't restore Orca metadata"
    fi
    if [[ -n $pr ]]; then
      orca worktree set --worktree "$sel" --pr "$pr" --json >/dev/null || warn "couldn't relink PR #$pr"
    fi
    while IFS= read -r url; do
      orca reference add --worktree "$sel" "$url" --json >/dev/null || warn "couldn't relink $url"
    done < <(jq -r '.orca.linkedItems[]? | .url? // empty' "$m")
  fi

  local tmpm
  tmpm=$(mktemp "$src/.manifest.XXXXXX")
  jq --arg at "$(date -u +%Y-%m-%dT%H:%M:%SZ)" --arg path "$path" \
    '.restoredAt = $at | .restoredTo = $path' "$m" >"$tmpm" && mv "$tmpm" "$m"

  echo "Restored $id to $path on $branch"
  echo "Resume a session with: cd $path && claude --resume"
  echo "The archive stays; delete it with: orca-archive drop $id"
}

cmd_drop() {
  [[ $# -eq 1 ]] || die "drop takes one archive"
  local src m
  src=$(resolve_archive "$1")
  m=$src/manifest.json
  git -C "$(jq -r .repo "$m")" update-ref -d "$(jq -r .ref "$m")" 2>/dev/null || true
  rm -rf "$src"
  echo "Dropped $(basename "$src")"
}

case ${1:-} in
  save|list|show|restore|drop) cmd=$1; shift; "cmd_$cmd" "$@" ;;
  -h|--help|help) usage ;;
  *) usage >&2; exit 2 ;;
esac

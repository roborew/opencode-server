# shellcheck shell=bash
# Shared worktree checks for the cleanup scripts (audit-orphans.sh,
# prune-sessions.sh). Read-only: nothing here changes a worktree or a git ref.
#
# Callers set CONTAINER (default opencode-server) before sourcing. Git and gh
# run inside that container when it is running (same paths, uid and GitHub
# token as the worktrees), else on the host.

CONTAINER="${CONTAINER:-${OPENCODE_CONTAINER:-opencode-server}}"
WORKTREES_DIR="${OPENCODE_WORKTREES_DIR:-$HOME/.local/share/opencode/worktree}"
WORKTREE_ALIAS="/var/opencode-xdg/opencode/worktree"
IN_CONTAINER=0
if docker inspect -f '{{.State.Running}}' "$CONTAINER" 2>/dev/null | grep -q true; then
  IN_CONTAINER=1
  RUN_AS="${OPENCODE_UID:-$(id -u)}:${OPENCODE_GID:-$(id -g)}"
fi

# Run a command where the worktrees and the GitHub token are.
in_env() {
  if [[ $IN_CONTAINER == 1 ]]; then
    docker exec -u "$RUN_AS" "$CONTAINER" "$@"
  else
    "$@"
  fi
}

# Map the container-only alias back to the shared host path.
host_path() {
  local p="$1"
  case "$p" in
    "$WORKTREE_ALIAS"/*) echo "$WORKTREES_DIR/${p#"$WORKTREE_ALIAS"/}" ;;
    *) echo "$p" ;;
  esac
}

# Is $1 inside the worktree store (either spelling)?
in_worktree_store() {
  local p="${1%/}"
  [[ "$p" == "$WORKTREES_DIR"/* || "$p" == "$WORKTREE_ALIAS"/* ]]
}

# worktree_state <path>  →  prints "STATE|reason", STATE one of:
#   GONE        the directory provably does not exist
#   FINISHABLE  PR merged, nothing uncommitted or unpushed (slice_finish it)
#   HOLDING     uncommitted/unpushed work, open or closed PR, or unreadable
#   MAIN        a main/master checkout, not a slice
worktree_state() {
  local wt="$1"
  # "absent" only when the parent is readable and searchable, so an
  # inaccessible path is never mistaken for a missing one; a failed probe
  # (container gone mid-run) discards whatever it printed.
  local presence
  presence="$(in_env sh -c '
    if [ -e "$1" ] || [ -L "$1" ]; then echo present
    elif d=$(dirname "$1") && [ -d "$d" ] && [ -x "$d" ] && [ -r "$d" ]; then echo absent
    else echo unknown; fi' _ "$wt" 2>/dev/null)" || presence=unknown
  case "$presence" in
    absent) echo "GONE|worktree $wt no longer exists"; return ;;
    present) ;;
    *) echo "HOLDING|could not check whether $wt exists"; return ;;
  esac
  local branch
  branch="$(in_env git -C "$wt" rev-parse --abbrev-ref HEAD 2>/dev/null || true)"
  if [[ -z "$branch" ]]; then
    echo "HOLDING|$wt exists but is not a readable git worktree"; return
  fi
  if [[ "$branch" == main || "$branch" == master ]]; then
    echo "MAIN|main checkout $wt ($branch)"; return
  fi
  local status dirty
  if ! status="$(in_env git -C "$wt" status --porcelain 2>/dev/null)"; then
    echo "HOLDING|could not read git status of $wt"; return
  fi
  dirty="$(grep -c . <<<"$status" || true)"
  if [[ "$dirty" != 0 ]]; then
    echo "HOLDING|$wt ($branch) has $dirty uncommitted path(s)"; return
  fi
  # Read-only: ask the remote for its tip instead of fetching, so no ref
  # (FETCH_HEAD, origin/<branch>) changes under the user.
  local remote unpushed
  remote="$(in_env git -C "$wt" ls-remote origin "refs/heads/$branch" 2>/dev/null | cut -f1 || true)"
  if [[ -n "$remote" ]]; then
    unpushed="$(in_env git -C "$wt" rev-list --count "$remote..HEAD" 2>/dev/null || echo "?")"
  elif [[ -n "$(in_env git -C "$wt" branch -r --contains HEAD 2>/dev/null || true)" ]]; then
    unpushed=0   # branch deleted after merge, but HEAD is on a remote-tracking ref
  else
    unpushed="?"
  fi
  if [[ "$unpushed" != 0 ]]; then
    echo "HOLDING|$wt ($branch) may have unpushed commits ($unpushed)"; return
  fi
  local state
  state="$(in_env sh -c "cd \"\$1\" && gh pr view \"\$2\" --json state -q .state" _ "$wt" "$branch" 2>/dev/null || true)"
  case "$state" in
    MERGED) echo "FINISHABLE|PR for $branch is merged; worktree clean and pushed" ;;
    CLOSED) echo "HOLDING|PR for $branch was closed unmerged — decide on the slice first" ;;
    OPEN) echo "HOLDING|PR for $branch is still open" ;;
    *) echo "HOLDING|could not read the PR state for $branch" ;;
  esac
}

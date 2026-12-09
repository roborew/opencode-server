#!/usr/bin/env bash
# Delete OpenCode sessions you no longer need, and list leftover worktrees.
#
# Read-only by default. It lists every session (archived ones too), groups
# child sessions under their top-level session, and decides per top-level
# session:
#
#   DELETE  a slice session whose worktree no longer exists, or a session in a
#           main checkout not updated for --older-than days (default 7). The
#           newest session in each main checkout is always kept, so the project
#           stays registered in OpenCode.
#   KEEP    a session whose worktree still exists, a recent session, or one
#           whose worktree state cannot be checked.
#
# Each surviving slice worktree is listed as FINISHABLE (PR merged, nothing
# uncommitted or unpushed: run slice_finish for it, then re-run this script)
# or HOLDING (with the reason). Worktrees and git refs are never touched.
#
# Usage (on the Docker host, from the opencode-server checkout, with the
# opencode-server container running):
#   ./scripts/prune-sessions.sh                       # report only
#   ./scripts/prune-sessions.sh --older-than 14       # main-checkout cut-off
#   ./scripts/prune-sessions.sh --apply               # delete DELETE rows
#   ./scripts/prune-sessions.sh --worktree-only       # leave main-checkout sessions
#
# Deleting a session removes it and its child sessions permanently. The
# GitHub issue and PR keep the slice's history.
set -euo pipefail

APPLY=0
OLDER_THAN=7
WORKTREE_ONLY=0
while [[ $# -gt 0 ]]; do
  case "$1" in
    --apply) APPLY=1 ;;
    --older-than)
      [[ "${2:-}" =~ ^[0-9]+$ ]] || { echo "--older-than needs a number of days" >&2; exit 2; }
      OLDER_THAN="$2"; shift ;;
    --worktree-only) WORKTREE_ONLY=1 ;;
    -h|--help) sed -n '2,27p' "$0"; exit 0 ;;
    *) echo "unknown option: $1" >&2; exit 2 ;;
  esac
  shift
done

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib/opencode-api.sh
source "${SCRIPT_DIR}/lib/opencode-api.sh"
load_env || true
# shellcheck source=lib/worktree-state.sh
source "${SCRIPT_DIR}/lib/worktree-state.sh"

if [[ $IN_CONTAINER != 1 ]]; then
  echo "note: container $CONTAINER is not running; checking worktrees on the host" >&2
fi

# Every session, unarchived and archived, deduplicated. Fail loudly: an
# unreadable list must never look like "nothing to prune".
fetch_sessions() {
  local live archived
  live="$(list_sessions_json)" || { echo "could not list sessions from $(opencode_base_url)" >&2; return 1; }
  archived="$(list_sessions_json "archived=true")" || { echo "could not list archived sessions" >&2; return 1; }
  python3 -c '
import json, sys
seen, out = set(), []
for doc in sys.argv[1:]:
    for s in json.loads(doc) or []:
        if s.get("id") and s["id"] not in seen:
            seen.add(s["id"]); out.append(s)
print(json.dumps(out))
' "$live" "$archived"
}

# One line per top-level session:
#   id \t kind(worktree|main) \t worktree-or-directory \t age-days \t children \t newest-in-dir(0|1) \t title \t child-ids
summarise() {
  python3 -c '
import json, sys, time
store, alias = sys.argv[1].rstrip("/"), sys.argv[2].rstrip("/")
sessions = json.load(sys.stdin)
by_id = {s["id"]: s for s in sessions}
def root(s):
    seen = set()
    while s.get("parentID") and s["parentID"] in by_id and s["id"] not in seen:
        seen.add(s["id"]); s = by_id[s["parentID"]]
    return s
def directory(s):
    return ((s.get("location") or {}).get("directory") or s.get("directory") or "").rstrip("/")
def updated(s):
    t = s.get("time") or {}
    v = t.get("updated") or t.get("created") or 0
    return v / 1000 if v > 1e12 else v
children = {}
for s in sessions:
    r = root(s)
    if r is not s:
        children.setdefault(r["id"], []).append(s["id"])
roots = [s for s in sessions if root(s) is s]
newest = {}
for s in roots:
    d = directory(s)
    if d not in newest or updated(s) > updated(newest[d]):
        newest[d] = s
now = time.time()
for s in roots:
    d = directory(s)
    kind, key = "main", d
    for base in (store, alias):
        if base and d.startswith(base + "/"):
            parts = d[len(base) + 1:].split("/")
            if len(parts) >= 2:   # <project id>/<slice name>[/subdir]
                kind, key = "worktree", base + "/" + parts[0] + "/" + parts[1]
            break
    age = int((now - updated(s)) // 86400) if updated(s) else -1
    title = (s.get("title") or "").replace("\t", " ").replace("\n", " ")[:60]
    kids = children.get(s["id"], [])
    print("\t".join([s["id"], kind, key or "-", str(age), str(len(kids)),
                     "1" if newest.get(d) is s else "0", title or "-", ",".join(kids) or "-"]))
' "$WORKTREES_DIR" "$WORKTREE_ALIAS"
}

sessions="$(fetch_sessions)"
rows="$(printf '%s' "$sessions" | summarise)"

declare -A WT_STATE=()
state_of() {
  local wt="$1"
  if [[ -z "${WT_STATE[$wt]+x}" ]]; then
    WT_STATE[$wt]="$(worktree_state "$wt")"
  fi
  printf '%s' "${WT_STATE[$wt]}"
}

# decide <kind> <key> <age> <newest>  →  "DELETE|reason" or "KEEP|reason"
decide() {
  local kind="$1" key="$2" age="$3" newest="$4" state reason
  if [[ "$kind" == worktree ]]; then
    IFS='|' read -r state reason <<<"$(state_of "$key")"
    case "$state" in
      GONE) echo "DELETE|$reason" ;;
      *) echo "KEEP|worktree still exists ($state)" ;;
    esac
    return
  fi
  if [[ $WORKTREE_ONLY == 1 ]]; then echo "KEEP|main checkout (--worktree-only)"; return; fi
  if [[ "$key" == - ]]; then echo "KEEP|no directory recorded"; return; fi
  if [[ "$newest" == 1 ]]; then echo "KEEP|newest session in $key"; return; fi
  if (( age < 0 )); then echo "KEEP|no timestamp"; return; fi
  if (( age < OLDER_THAN )); then echo "KEEP|updated ${age}d ago"; return; fi
  echo "DELETE|main checkout, idle ${age}d"
}

n_delete=0 n_keep=0 n_children=0 n_deleted=0 n_failed=0
plan=""
while IFS=$'\t' read -r id kind key age kids newest title _; do
  [[ -n "$id" ]] || continue
  [[ "$title" != - ]] || title=""
  IFS='|' read -r verdict reason <<<"$(decide "$kind" "$key" "$age" "$newest")"
  if [[ "$verdict" == DELETE ]]; then
    n_delete=$((n_delete + 1)); n_children=$((n_children + kids))
    plan+="${id}"$'\t'"${kind}"$'\t'"${key}"$'\t'"${age}"$'\t'"${newest}"$'\n'
  else
    n_keep=$((n_keep + 1))
  fi
  printf '%-6s %-32s %4sd %3s child  %-40s %s\n' "$verdict" "$id" "$age" "$kids" "${title:-(untitled)}" "$reason"
done <<<"$rows"

echo
echo "Surviving slice worktrees:"
found=0
if [[ $IN_CONTAINER == 1 || -d "$WORKTREES_DIR" ]]; then
  while IFS= read -r wt; do
    [[ -n "$wt" ]] || continue
    found=1
    IFS='|' read -r state reason <<<"$(state_of "$wt")"
    case "$state" in
      FINISHABLE) printf '  FINISHABLE  %s\n              %s — run slice_finish for it\n' "$wt" "$reason" ;;
      GONE) ;;
      *) printf '  %-10s  %s\n              %s\n' "$state" "$wt" "$reason" ;;
    esac
  done < <(in_env find "$WORKTREES_DIR" -mindepth 2 -maxdepth 2 -type d 2>/dev/null | sort)
fi
[[ $found == 1 ]] || echo "  (none found under $WORKTREES_DIR)"

echo
echo "Sessions: $n_delete to delete (plus $n_children child sessions), $n_keep kept."
if [[ $APPLY != 1 ]]; then
  [[ $n_delete == 0 ]] || echo "Report only. Re-run with --apply to delete the DELETE rows."
  exit 0
fi

# Re-check each candidate right before deleting it: the worktree must still be
# gone, and a main-checkout session must still be idle and not the newest.
fresh="$(printf '%s' "$(fetch_sessions)" | summarise)"
while IFS=$'\t' read -r id kind key age newest; do
  [[ -n "$id" ]] || continue
  line="$(awk -F'\t' -v id="$id" '$1 == id' <<<"$fresh")"
  if [[ -z "$line" ]]; then echo "gone already: $id"; continue; fi
  IFS=$'\t' read -r _ kind key age _ newest _ kid_ids <<<"$line"
  unset "WT_STATE[$key]" 2>/dev/null || true
  IFS='|' read -r verdict reason <<<"$(decide "$kind" "$key" "$age" "$newest")"
  if [[ "$verdict" != DELETE ]]; then echo "skipped $id: $reason"; continue; fi
  # Children first, then the parent (404 counts as gone).
  child_failed=0
  if [[ "$kid_ids" != - ]]; then
    IFS=',' read -ra kids_arr <<<"$kid_ids"
    for kid in "${kids_arr[@]}"; do
      api_delete "/api/session/$kid" || child_failed=1
    done
  fi
  if [[ $child_failed == 0 ]] && api_delete "/api/session/$id"; then
    echo "deleted $id ($reason)"; n_deleted=$((n_deleted + 1))
  else
    echo "FAILED to delete $id" >&2; n_failed=$((n_failed + 1))
  fi
done <<<"$plan"
echo "Deleted $n_deleted session(s); $n_failed failed."
[[ $n_failed == 0 ]]

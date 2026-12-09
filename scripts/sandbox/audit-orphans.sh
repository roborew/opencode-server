#!/usr/bin/env bash
# Audit (and optionally remove) slice sandboxes left running on this host.
#
# Read-only by default: it lists every oc-sandbox Compose project (named
# s<issue>-<hash>) and every `sandbox` CLI sibling (opencode-sandbox-<id>),
# works out which worktree each belongs to, and classifies it:
#
#   REMOVE  the worktree is gone, or its PR is merged and nothing in the
#           worktree is uncommitted or unpushed. The sandbox only holds test
#           state rebuilt from the worktree, so removing it loses nothing.
#   KEEP    the worktree has uncommitted or unpushed work, its PR is still
#           open, or the merge state cannot be checked. Left alone.
#   REVIEW  a main-checkout sandbox (s0-*) or a project whose worktree cannot
#           be determined (volumes only). Listed with its volumes so you can
#           decide; removed only with --include-review.
#
# Usage (on the Docker host, from the opencode-server checkout):
#   ./scripts/sandbox/audit-orphans.sh                    # report only
#   ./scripts/sandbox/audit-orphans.sh --apply            # remove REMOVE rows
#   ./scripts/sandbox/audit-orphans.sh --apply --images   # ...and their built images
#   ./scripts/sandbox/audit-orphans.sh --apply --include-review
#
# Git and gh checks run inside the opencode-server container (same paths, same
# GitHub token, same uid as the worktrees) when it is running, else on the host.
# Worktrees are never touched: finish those with slice_finish from central build.
set -euo pipefail

APPLY=0
IMAGES=0
INCLUDE_REVIEW=0
CONTAINER="${OPENCODE_CONTAINER:-opencode-server}"
for arg in "$@"; do
  case "$arg" in
    --apply) APPLY=1 ;;
    --images) IMAGES=1 ;;
    --include-review) INCLUDE_REVIEW=1 ;;
    -h|--help) sed -n '2,27p' "$0"; exit 0 ;;
    *) echo "unknown option: $arg" >&2; exit 2 ;;
  esac
done

command -v docker >/dev/null || { echo "docker not found" >&2; exit 1; }

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=../lib/worktree-state.sh
source "${SCRIPT_DIR}/../lib/worktree-state.sh"

# classify <worktree> <kind>  →  prints "VERDICT|reason"
classify() {
  local wt="$1" kind="$2"
  if [[ -z "$wt" ]]; then
    echo "REVIEW|worktree unknown (no containers left to read it from)"; return
  fi
  if [[ "$kind" == main ]]; then
    echo "REVIEW|main-checkout sandbox for $wt; rebuilt on next test run"; return
  fi
  local state reason
  IFS='|' read -r state reason < <(worktree_state "$wt")
  case "$state" in
    GONE) echo "REMOVE|$reason" ;;
    FINISHABLE) echo "REMOVE|$reason (finish it with slice_finish)" ;;
    MAIN) echo "REVIEW|$reason; rebuilt on next test run" ;;
    *) echo "KEEP|$reason" ;;
  esac
}

remove_project() {
  local p="$1" f="label=com.docker.compose.project=$1"
  docker ps -aq --filter "$f" | xargs -r docker rm -f -v >/dev/null
  docker volume ls -q --filter "$f" | xargs -r docker volume rm >/dev/null
  docker network ls -q --filter "$f" | xargs -r docker network rm >/dev/null
  if [[ $IMAGES == 1 ]]; then
    docker images --format '{{.Repository}}:{{.Tag}}' | grep "^${p}-" | xargs -r docker rmi >/dev/null || true
  fi
}

remove_sibling() {
  local id="$1"
  if [[ $IN_CONTAINER == 1 ]]; then
    docker exec "$CONTAINER" sandbox destroy --id "$id" >/dev/null
  else
    docker rm -f "opencode-sandbox-$id" >/dev/null
    docker rm -f "opencode-sandbox-route-$id" >/dev/null 2>&1 || true
  fi
}

# Discovery must not fail silently into "nothing found".
docker info >/dev/null 2>&1 || { echo "cannot reach the Docker daemon" >&2; exit 1; }
labels_ps="$(docker ps -a --format '{{.Label "com.docker.compose.project"}}')" || exit 1
labels_vol="$(docker volume ls --format '{{.Label "com.docker.compose.project"}}')" || exit 1
labels_net="$(docker network ls --format '{{.Label "com.docker.compose.project"}}')" || exit 1
siblings="$(docker ps -a --filter label=opencode.sandbox=true --filter label=opencode.sandbox.worktree \
          --format '{{.Label "opencode.sandbox.id"}}|{{.Label "opencode.sandbox.worktree"}}')" || exit 1

declare -A seen=()
declare -A wt_of=()
rows=()

# oc-sandbox Compose projects: containers, volumes and networks all carry the label.
while read -r p; do
  [[ "$p" =~ ^s[0-9]+-[0-9a-f]{6}$ ]] || continue
  [[ -n "${seen[$p]:-}" ]] && continue
  seen[$p]=1
  wt="$(docker ps -a --filter "label=com.docker.compose.project=$p" \
          --format '{{.Label "com.docker.compose.project.working_dir"}}' | head -n1)"
  wt="$(host_path "$wt")"
  running="$(docker ps -q --filter "label=com.docker.compose.project=$p" | wc -l | tr -d ' ')"
  vols="$(docker volume ls -q --filter "label=com.docker.compose.project=$p" | paste -sd, -)"
  kind=slice; [[ "$p" == s0-* ]] && kind=main
  IFS='|' read -r verdict reason < <(classify "$wt" "$kind")
  wt_of[compose:$p]="$wt|$kind"
  rows+=("$verdict|compose|$p|$running|${vols:--}|$reason")
done < <(printf '%s\n%s\n%s\n' "$labels_ps" "$labels_vol" "$labels_net" | sort -u)

# `sandbox` CLI Sysbox siblings (route helpers are removed with their sibling).
while IFS='|' read -r id wt; do
  [[ -z "$id" ]] && continue
  IFS='|' read -r verdict reason < <(classify "$(host_path "$wt")" slice)
  wt_of[sibling:$id]="$(host_path "$wt")|slice"
  running="$(docker ps -q --filter "name=^opencode-sandbox-${id}$" | wc -l | tr -d ' ')"
  rows+=("$verdict|sibling|$id|$running|(inside the box)|$reason")
done <<<"$siblings"

if [[ ${#rows[@]} == 0 ]]; then
  echo "No slice sandboxes found."
  exit 0
fi

printf '%-7s %-8s %-22s %-8s %s\n' VERDICT KIND ID RUNNING "REASON / VOLUMES"
for row in "${rows[@]}"; do
  IFS='|' read -r verdict kind id running vols reason <<<"$row"
  printf '%-7s %-8s %-22s %-8s %s\n' "$verdict" "$kind" "$id" "$running" "$reason"
  [[ "$vols" != - ]] && printf '%-48s volumes: %s\n' "" "$vols"
done

if [[ $APPLY == 0 ]]; then
  echo
  echo "Report only. Re-run with --apply to remove the REMOVE rows (add --include-review for REVIEW rows)."
  exit 0
fi

echo
for row in "${rows[@]}"; do
  IFS='|' read -r verdict kind id _ _ _ <<<"$row"
  if [[ "$verdict" == REMOVE || ( "$verdict" == REVIEW && $INCLUDE_REVIEW == 1 ) ]]; then
    # Re-classify right before removing: the worktree may have changed since
    # the report (new edits, a test run). Only an unchanged verdict proceeds.
    IFS='|' read -r rwt rkind <<<"${wt_of[$kind:$id]}"
    # Identity: the id must still belong to the same worktree it was judged on.
    if [[ "$kind" == compose ]]; then
      cur="$(docker ps -a --filter "label=com.docker.compose.project=$id" \
               --format '{{.Label "com.docker.compose.project.working_dir"}}' | head -n1)"
    else
      cur="$(docker ps -a --filter "name=^opencode-sandbox-${id}$" \
               --format '{{.Label "opencode.sandbox.worktree"}}' | head -n1)"
    fi
    cur="$(host_path "$cur")"
    if [[ -n "$cur" && "$cur" != "$rwt" ]]; then
      echo "skipped $kind $id: now belongs to $cur, not $rwt"
      continue
    fi
    IFS='|' read -r now reason < <(classify "$rwt" "$rkind")
    if [[ "$now" != "$verdict" ]]; then
      echo "skipped $kind $id: now $now — $reason"
      continue
    fi
    # A one-off container (`compose run`) is a test or check in progress: leave
    # that sandbox for the next audit rather than cut the run short.
    if [[ "$kind" == compose ]] && [[ -n "$(docker ps -q --filter "label=com.docker.compose.project=$id" \
          --filter label=com.docker.compose.oneoff=True)" ]]; then
      echo "skipped $kind $id: a test run is in progress"
      continue
    fi
    if [[ "$kind" == compose ]]; then remove_project "$id"; else remove_sibling "$id"; fi
    echo "removed $kind $id"
  fi
done
echo "Done. Run sandbox_reap (or /build) in each repo so stale records under .git/opencode/sandboxes/ are cleared."

#!/usr/bin/env bash
# Nightly Docker clean-up for the OpenCode host.
#
# Removes only what OpenCode's slices created:
#   1. sandboxes of finished slices (worktree gone, or PR merged with nothing
#      uncommitted or unpushed): containers, volumes, networks, built images.
#      Delegated to scripts/sandbox/audit-orphans.sh, which re-checks each one.
#   2. superseded slice images: untagged, labelled with a slice Compose project
#      (s<issue>-<hash>), older than MAX_AGE_HOURS and used by no container.
#   3. build cache unused for MAX_AGE_HOURS. Docker does not record who made a
#      cache entry, so this one step is not slice-only. No container or image
#      depends on it; later builds just take longer.
#
# Never runs a host-wide `container prune`, `image prune` or `volume prune`:
# after a Docker crash the services are stopped too, and a host-wide prune
# deletes them (29 Dec 2026: Traefik, MCP Jungle and SigNoz).
#
# Usage:
#   ./scripts/host/docker-cleanup.sh              # report only, changes nothing
#   ./scripts/host/docker-cleanup.sh --apply      # remove
#
# Installed as a systemd timer by scripts/host/install-docker-cleanup.sh.
set -euo pipefail

APPLY=0
for arg in "$@"; do
  case "$arg" in
    --apply) APPLY=1 ;;
    -h|--help) sed -n '2,24p' "$0"; exit 0 ;;
    *) echo "unknown option: $arg" >&2; exit 2 ;;
  esac
done

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
AUDIT="${DOCKER_CLEANUP_AUDIT:-${SCRIPT_DIR}/../sandbox/audit-orphans.sh}"
# In the home directory, so the nightly run and a run by hand share one lock.
LOCK_FILE="${DOCKER_CLEANUP_LOCK:-${HOME:?HOME is not set}/.docker-cleanup.lock}"
MAX_AGE_HOURS="${DOCKER_CLEANUP_MAX_AGE_HOURS:-72}"
SLICE_PROJECT='^s[0-9]+-[0-9a-f]{6}$'
PROJECT_LABEL='com.docker.compose.project'

[[ "$MAX_AGE_HOURS" =~ ^[1-9][0-9]*$ ]] || { echo "DOCKER_CLEANUP_MAX_AGE_HOURS must be a positive whole number" >&2; exit 2; }
for tool in docker flock; do
  command -v "$tool" >/dev/null || { echo "$tool not found" >&2; exit 1; }
done
docker info >/dev/null 2>&1 || { echo "cannot reach the Docker daemon" >&2; exit 1; }

exec 9>"$LOCK_FILE"
lock_status=0
flock -n -E 75 9 || lock_status=$?
case "$lock_status" in
  0) ;;
  75) echo "SKIP: another clean-up is already running"; exit 0 ;;
  *) echo "could not take the lock $LOCK_FILE (flock exit $lock_status)" >&2; exit 1 ;;
esac

FAILED=0

echo "== Finished slice sandboxes"
audit_args=()
if [[ $APPLY == 1 ]]; then audit_args=(--apply --images); fi
bash "$AUDIT" ${audit_args[@]+"${audit_args[@]}"} || { echo "sandbox audit failed" >&2; FAILED=1; }

echo
echo "== Superseded slice images older than ${MAX_AGE_HOURS}h"
cutoff="$(date -u -d "-${MAX_AGE_HOURS} hours" +%s)"
in_use="$(docker ps -aq --no-trunc | xargs -r docker inspect -f '{{.Image}}' | sort -u)" || in_use=ERROR
stale=()
if [[ "$in_use" == ERROR ]]; then
  # Fail closed: without the list, an image could still belong to a container.
  echo "could not list the images in use; images skipped" >&2
  FAILED=1
else
  images="$(docker image ls -q --no-trunc --filter dangling=true --filter "label=${PROJECT_LABEL}" | sort -u \
    | xargs -r docker image inspect -f "{{.Id}}|{{.Created}}|{{index .Config.Labels \"${PROJECT_LABEL}\"}}")" \
    || { echo "could not read every image; the rest are left for next time" >&2; FAILED=1; }
  while IFS='|' read -r id created project; do
    [[ "$project" =~ $SLICE_PROJECT ]] || continue
    grep -qxF "$id" <<<"$in_use" && continue
    made="$(date -u -d "$created" +%s 2>/dev/null)" || continue
    (( made < cutoff )) && stale+=("$id")
  done <<<"$images"
  echo "${#stale[@]} image(s)"
  if [[ $APPLY == 1 && ${#stale[@]} -gt 0 ]]; then
    removed=0
    for id in "${stale[@]}"; do
      # No --force: Docker itself refuses an image that something still uses.
      if docker image rm "$id" >/dev/null 2>&1; then removed=$((removed + 1)); fi
    done
    echo "removed ${removed}"
  fi
fi

echo
echo "== Build cache unused for ${MAX_AGE_HOURS}h"
if [[ $APPLY == 0 ]]; then
  docker system df | awk 'NR == 1 || /^Build Cache/' || true
elif pgrep -f 'Runner\.Worker' >/dev/null 2>&1; then
  echo "SKIP: a CI job is running"
else
  docker builder prune -af --filter "until=${MAX_AGE_HOURS}h" | tail -n1 || { echo "build cache prune failed" >&2; FAILED=1; }
fi

echo
docker system df || true
if [[ $APPLY == 0 ]]; then echo; echo "Report only. Re-run with --apply to remove."; fi
exit "$FAILED"

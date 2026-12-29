#!/usr/bin/env bash
# The nightly clean-up must only ever remove what OpenCode's slices created.
# Runs against a stub `docker` that records every call; needs no daemon.
# shellcheck disable=SC2016,SC2034
set -uo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
FAIL=0
check() { if eval "$2"; then echo "PASS $1"; else echo "FAIL $1"; FAIL=1; fi; }

mkdir -p "$TMP/bin"
OLD="$(date -u -d '-10 days' +%Y-%m-%dT%H:%M:%S.123456789Z)"
NEW="$(date -u -d '-2 hours' +%Y-%m-%dT%H:%M:%S.123456789Z)"
export OLD NEW CALLS="$TMP/calls"

cat >"$TMP/bin/docker" <<'STUB'
#!/usr/bin/env bash
echo "docker $*" >>"$CALLS"
case "$1 ${2:-}" in
  "info "*) exit 0 ;;
  "ps "*) [[ -n "${PS_FAILS:-}" ]] && exit 1; echo c1 ;;
  "inspect "*) echo sha256:inuse ;;
  "image ls")
    # Without this filter Docker also lists tagged images still in service.
    [[ " $* " == *" --filter dangling=true "* ]] || echo sha256:slice-tagged
    printf 'sha256:%s\n' slice-old slice-new inuse ci blocshed traefik nolabel ;;
  "image inspect")
    [[ " $* " == *" sha256:slice-tagged "* ]] && echo "sha256:slice-tagged|$OLD|s121-0a1b2c"
    echo "sha256:slice-old|$OLD|s121-0a1b2c"
    echo "sha256:slice-new|$NEW|s121-0a1b2c"
    echo "sha256:inuse|$OLD|s269-aabbcc"
    echo "sha256:ci|$OLD|fatebox-ci-123"
    echo "sha256:blocshed|$OLD|blocshed"
    echo "sha256:traefik|$OLD|traefik"
    echo "sha256:nolabel|$OLD|" ;;
esac
exit 0
STUB
cat >"$TMP/bin/pgrep" <<'STUB'
#!/usr/bin/env bash
[[ -n "${CI_RUNNING:-}" ]]
STUB
cat >"$TMP/audit" <<'STUB'
echo "audit $*" >>"$CALLS"
exit "${AUDIT_EXIT:-0}"
STUB
chmod +x "$TMP/bin/"*
export PATH="$TMP/bin:$PATH" DOCKER_CLEANUP_AUDIT="$TMP/audit" DOCKER_CLEANUP_LOCK="$TMP/lock"

run() { : >"$CALLS"; OUT="$("$REPO_ROOT/scripts/host/docker-cleanup.sh" "$@" 2>&1)"; CODE=$?; }

run
check "report exits 0" '[[ $CODE == 0 ]]'
check "report removes nothing" '! grep -Eq " rm | rmi |prune|--apply" "$CALLS"'
check "report counts one stale slice image" 'grep -qx "1 image(s)" <<<"$OUT"'

run --apply
check "apply exits 0" '[[ $CODE == 0 ]]'
check "apply hands sandboxes to the audit" 'grep -qx "audit --apply --images" "$CALLS"'
check "only the old, unused slice image is removed" '[[ "$(grep "^docker image rm" "$CALLS")" == "docker image rm sha256:slice-old" ]]'
check "no host-wide container, image, volume or system prune" '! grep -Eq "docker (container|image|volume|system|network) prune" "$CALLS"'
check "build cache is limited by age" 'grep -qx "docker builder prune -af --filter until=72h" "$CALLS"'

CI_RUNNING=1 run --apply
check "build cache is left alone during a CI job" '! grep -q "builder prune" "$CALLS"'

PS_FAILS=1 run --apply
check "unknown images in use: none removed, run fails" '[[ $CODE != 0 ]] && ! grep -q "image rm" "$CALLS"'

AUDIT_EXIT=1 run --apply
check "a failed audit fails the run" '[[ $CODE != 0 ]]'

DOCKER_CLEANUP_MAX_AGE_HOURS=0 run --apply
check "a zero age is refused" '[[ $CODE == 2 ]] && [[ ! -s "$CALLS" ]]'

(
  exec 8>"$TMP/lock"; flock -n 8
  run --apply
  check "a second run at the same time is skipped" '[[ $CODE == 0 ]] && ! grep -q audit "$CALLS"'
  exit "$FAIL"
) || FAIL=1

printf '#!/bin/sh\nexit 2\n' >"$TMP/bin/flock"; chmod +x "$TMP/bin/flock"
run --apply
check "a lock error fails the run" '[[ $CODE != 0 ]] && ! grep -q audit "$CALLS"'
rm "$TMP/bin/flock"

check "nightly and manual runs share one lock" '! grep -q LOCK "$REPO_ROOT/scripts/host/systemd/docker-cleanup.service"'

# Installer: renders the units and retires the old script, without root.
if [[ "$(id -u)" == 0 ]]; then
  echo "SKIP installer (it refuses to run as root)"
else
  mkdir -p "$TMP/units" "$TMP/work trees"
  echo old >"$TMP/old.sh"
  printf '#!/bin/sh\necho "systemctl $*" >>"$CALLS"\n' >"$TMP/bin/systemctl"; chmod +x "$TMP/bin/systemctl"
  : >"$CALLS"
  install_from() { (cd "$TMP" && SUDO="" SYSTEMD_UNIT_DIR="$TMP/units" OLD_CLEANUP_SCRIPT="$TMP/old.sh" \
    "$REPO_ROOT/scripts/host/install-docker-cleanup.sh" "$1" >/dev/null 2>&1); }
  install_from "work trees"
  check "a relative worktrees path is stored in full" 'grep -qxF "Environment=\"OPENCODE_WORKTREES_DIR=$TMP/work trees\"" "$TMP/units/docker-cleanup.service"'
  check "installer fills in every placeholder" '! grep -q "@[A-Z_]*@" "$TMP/units/docker-cleanup.service"'
  check "service runs as the calling user" 'grep -qx "User=$(id -un)" "$TMP/units/docker-cleanup.service"'
  check "old script is kept but not executable" '[[ ! -e "$TMP/old.sh" && -e "$TMP/old.sh.replaced" && ! -x "$TMP/old.sh.replaced" ]]'
  check "timer is enabled" 'grep -q "systemctl enable --now docker-cleanup.timer" "$CALLS"'
  mkdir -p "$TMP/work%n&trees"
  check "a path systemd would misread is refused" '! install_from "work%n&trees"'
  printf '#!/bin/sh\nexit 1\n' >"$TMP/bin/systemctl"
  check "a systemd failure fails the install" '! install_from "work trees"'
fi
exit "$FAIL"

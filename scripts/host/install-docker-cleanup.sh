#!/usr/bin/env bash
# Install (or update) the nightly Docker clean-up timer on this host.
# Run as the user that owns the worktrees; it asks for sudo only to write the
# two systemd units and to retire the old root-owned script.
#
#   ./scripts/host/install-docker-cleanup.sh /path/to/worktrees
set -euo pipefail

[[ "$(id -u)" != 0 ]] || { echo "run this as your own user, not with sudo" >&2; exit 1; }
WORKTREES_DIR="${1:-${OPENCODE_WORKTREES_DIR:-}}"
[[ -n "$WORKTREES_DIR" ]] || { echo "usage: $0 /path/to/worktrees" >&2; exit 2; }
[[ -d "$WORKTREES_DIR" ]] || { echo "not a directory: $WORKTREES_DIR" >&2; exit 1; }
WORKTREES_DIR="$(cd "$WORKTREES_DIR" && pwd)"
docker info >/dev/null 2>&1 || { echo "$(id -un) cannot reach Docker; add it to the docker group first" >&2; exit 1; }

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
# systemd gives %, $, quotes and backslashes a meaning of their own.
for path in "$WORKTREES_DIR" "$REPO_ROOT"; do
  [[ "$path" =~ ^[A-Za-z0-9\ ._/+-]+$ ]] || { echo "unsupported character in path: $path" >&2; exit 1; }
done
UNIT_DIR="${SYSTEMD_UNIT_DIR:-/etc/systemd/system}"
OLD_SCRIPT="${OLD_CLEANUP_SCRIPT:-/usr/local/sbin/docker-cleanup.sh}"
SUDO="${SUDO-sudo}"

rendered="$(mktemp)"
trap 'rm -f "$rendered"' EXIT
unit="$(<"${REPO_ROOT}/scripts/host/systemd/docker-cleanup.service")"
unit="${unit//@USER@/"$(id -un)"}"
unit="${unit//@WORKTREES_DIR@/"$WORKTREES_DIR"}"
unit="${unit//@REPO_ROOT@/"$REPO_ROOT"}"
printf '%s\n' "$unit" >"$rendered"

$SUDO install -m 644 "$rendered" "${UNIT_DIR}/docker-cleanup.service"
$SUDO install -m 644 "${REPO_ROOT}/scripts/host/systemd/docker-cleanup.timer" "${UNIT_DIR}/docker-cleanup.timer"
# Keep the old host-wide script for reference, but out of reach of a stray call.
if [[ -e "$OLD_SCRIPT" ]]; then
  $SUDO mv "$OLD_SCRIPT" "${OLD_SCRIPT}.replaced"
  $SUDO chmod 600 "${OLD_SCRIPT}.replaced"
fi
if ! { $SUDO systemctl daemon-reload && $SUDO systemctl enable --now docker-cleanup.timer; }; then
  echo "The timer is NOT running, and the old clean-up is retired. Fix the systemd error above and run this again." >&2
  exit 1
fi
echo "Installed. Preview: ${REPO_ROOT}/scripts/host/docker-cleanup.sh"
echo "Logs: journalctl -u docker-cleanup.service"

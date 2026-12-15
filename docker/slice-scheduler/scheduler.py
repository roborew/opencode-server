#!/usr/bin/env python3
"""slice-scheduler: run the slice tick for every project, on a schedule.

opencode-config-v2 ADR 0021. Every SLICE_TICK_MINUTES this calls

    POST /api/rpc/oc-slices/tick?location[directory]=<main checkout>

for each registered OpenCode project that has used slices (its checkout has a
`.git/opencode` directory). The tick itself lives in the oc-worktree plugin and
is idempotent, so a missed or repeated call is harmless. Calling it also sets
the project's plugins up again, which re-arms its PR monitors.

Standard library only. Pause every project with SLICE_TICK_PAUSED=1 or by
stopping this container. Each project is off until /autopilot on in OpenCode,
and off again after every OpenCode restart; /autopilot off turns one off.
"""

from __future__ import annotations

import base64
import json
import os
import sys
import time
import urllib.error
import urllib.parse
import urllib.request

BASE = os.environ.get("OPENCODE_URL", "http://opencode:4097").rstrip("/")
PASSWORD = os.environ.get("OPENCODE_SERVER_PASSWORD", "")
MINUTES = float(os.environ.get("SLICE_TICK_MINUTES", "10") or 10)
START_DELAY = float(os.environ.get("SLICE_TICK_START_DELAY_SECONDS", "90") or 90)
TICK_TIMEOUT = float(os.environ.get("SLICE_TICK_TIMEOUT_SECONDS", "900") or 900)
HEARTBEAT = os.environ.get("SLICE_TICK_HEARTBEAT", "/tmp/slice-scheduler.last")


def log(message: str) -> None:
    stamp = time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime())
    print(f"{stamp} [slice-scheduler] {message}", flush=True)


def request(method: str, path: str, body: dict | None = None, timeout: float = 30) -> tuple[int, str]:
    data = json.dumps(body).encode() if body is not None else None
    req = urllib.request.Request(f"{BASE}{path}", data=data, method=method)
    token = base64.b64encode(f"opencode:{PASSWORD}".encode()).decode()
    req.add_header("Authorization", f"Basic {token}")
    if data is not None:
        req.add_header("Content-Type", "application/json")
    try:
        with urllib.request.urlopen(req, timeout=timeout) as res:
            return res.status, res.read().decode("utf-8", "replace")
    except urllib.error.HTTPError as error:
        return error.code, error.read().decode("utf-8", "replace")


def project_dirs(payload: object) -> list[str]:
    """The main checkouts of the server's projects that have used slices."""
    items = payload if isinstance(payload, list) else (payload or {}).get("data", []) if isinstance(payload, dict) else []
    dirs: list[str] = []
    for item in items:
        if not isinstance(item, dict):
            continue
        directory = str(item.get("canonical") or item.get("worktree") or item.get("directory") or "").rstrip("/")
        if not directory or directory in dirs:
            continue
        if os.path.isdir(os.path.join(directory, ".git", "opencode")):
            dirs.append(directory)
    return dirs


def tick(directory: str) -> str:
    query = urllib.parse.urlencode({"location[directory]": directory})
    status, text = request("POST", f"/api/rpc/oc-slices/tick?{query}", {"input": {"action": "run"}}, TICK_TIMEOUT)
    if status != 200:
        return f"HTTP {status}: {text.strip()[:300]}"
    try:
        payload = json.loads(text)
    except ValueError:
        return text.strip()[:500]
    result = payload.get("result") if isinstance(payload, dict) else None
    if result is None and isinstance(payload, dict):
        result = (payload.get("output") or payload.get("data") or {}).get("result") if isinstance(payload.get("output") or payload.get("data"), dict) else None
    return str(result if result is not None else payload)[:1000]


def paused() -> bool:
    return os.environ.get("SLICE_TICK_PAUSED", "").strip().lower() in ("1", "true", "yes")


def healthy(now: float | None = None) -> bool:
    """Docker health: paused on purpose, or a pass finished within three intervals."""
    if paused():
        return True
    try:
        with open(HEARTBEAT) as f:
            last = float(f.read().strip() or 0)
    except (OSError, ValueError):
        return False
    return (now if now is not None else time.time()) - last < MINUTES * 180 + 300


def run_once() -> int:
    if paused():
        log("paused (SLICE_TICK_PAUSED); nothing done")
        return 0
    try:
        status, text = request("GET", "/api/project", timeout=30)
    except Exception as error:  # the server is restarting: the next run retries
        log(f"server unreachable: {error}")
        return 1
    if status != 200:
        log(f"could not list projects: HTTP {status}")
        return 1
    try:
        dirs = project_dirs(json.loads(text))
    except ValueError:
        log("could not read the project list")
        return 1
    if not dirs:
        log("no projects with slices")
    for directory in dirs:
        try:
            log(f"{directory}: {tick(directory)}")
        except Exception as error:
            log(f"{directory}: tick failed: {error}")
    try:
        with open(HEARTBEAT, "w") as f:
            f.write(str(int(time.time())))
    except OSError:
        pass
    return 0


def main() -> int:
    if "--health" in sys.argv:
        return 0 if healthy() else 1
    if "--once" in sys.argv:
        return run_once()
    log(f"every {MINUTES:g} min against {BASE}; first run in {START_DELAY:g} s")
    time.sleep(START_DELAY)
    while True:
        started = time.time()
        run_once()
        time.sleep(max(5.0, MINUTES * 60 - (time.time() - started)))


if __name__ == "__main__":
    sys.exit(main())

#!/usr/bin/env python3
"""Tests for docker/slice-scheduler/scheduler.py against a stub OpenCode API."""

import importlib.util
import json
import os
import tempfile
import threading
import unittest
from http.server import BaseHTTPRequestHandler, HTTPServer
from pathlib import Path
from urllib.parse import parse_qs, urlparse

ROOT = Path(__file__).resolve().parent.parent
CALLS: list[tuple[str, str, dict]] = []
STATE = {"projects": [], "tick_status": 200}


class Stub(BaseHTTPRequestHandler):
    def log_message(self, *args):
        pass

    def _send(self, status, payload):
        body = json.dumps(payload).encode()
        self.send_response(status)
        self.send_header("Content-Type", "application/json")
        self.end_headers()
        self.wfile.write(body)

    def do_GET(self):
        CALLS.append(("GET", self.path, {"auth": self.headers.get("Authorization")}))
        self._send(200, STATE["projects"])

    def do_POST(self):
        length = int(self.headers.get("Content-Length") or 0)
        body = json.loads(self.rfile.read(length) or b"{}")
        CALLS.append(("POST", self.path, body))
        query = parse_qs(urlparse(self.path).query)
        self._send(STATE["tick_status"], {"result": f"ticked {query['location[directory]'][0]}"})


def load(port):
    os.environ["OPENCODE_URL"] = f"http://127.0.0.1:{port}"
    os.environ["OPENCODE_SERVER_PASSWORD"] = "secret"
    os.environ["SLICE_TICK_HEARTBEAT"] = os.path.join(tempfile.mkdtemp(), "last")
    spec = importlib.util.spec_from_file_location("scheduler", ROOT / "docker/slice-scheduler/scheduler.py")
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


class SchedulerTest(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.server = HTTPServer(("127.0.0.1", 0), Stub)
        threading.Thread(target=cls.server.serve_forever, daemon=True).start()

    @classmethod
    def tearDownClass(cls):
        cls.server.shutdown()

    def setUp(self):
        CALLS.clear()
        STATE["tick_status"] = 200
        os.environ.pop("SLICE_TICK_PAUSED", None)
        self.tmp = tempfile.TemporaryDirectory()
        base = Path(self.tmp.name)
        self.used = base / "blocshed"
        (self.used / ".git" / "opencode").mkdir(parents=True)
        self.unused = base / "notes"
        (self.unused / ".git").mkdir(parents=True)
        STATE["projects"] = [
            {"id": "p1", "canonical": str(self.used)},
            {"id": "p2", "canonical": str(self.unused)},
            {"id": "p3", "worktree": str(self.used) + "/"},
            {"id": "p4"},
        ]
        self.scheduler = load(self.server.server_address[1])

    def tearDown(self):
        self.tmp.cleanup()

    def test_ticks_each_project_that_used_slices_once(self):
        self.assertEqual(self.scheduler.run_once(), 0)
        posts = [c for c in CALLS if c[0] == "POST"]
        self.assertEqual(len(posts), 1)
        method, path, body = posts[0]
        self.assertTrue(path.startswith("/api/rpc/oc-slices/tick?"))
        self.assertEqual(parse_qs(urlparse(path).query)["location[directory]"], [str(self.used)])
        self.assertEqual(body, {"input": {"action": "run"}})
        get = [c for c in CALLS if c[0] == "GET"][0]
        self.assertTrue(get[2]["auth"].startswith("Basic "))
        self.assertTrue(os.path.exists(os.environ["SLICE_TICK_HEARTBEAT"]))

    def test_paused_does_nothing(self):
        os.environ["SLICE_TICK_PAUSED"] = "1"
        self.assertEqual(self.scheduler.run_once(), 0)
        self.assertEqual(CALLS, [])

    def test_a_failed_tick_is_logged_and_the_run_continues(self):
        STATE["tick_status"] = 404
        self.assertEqual(self.scheduler.run_once(), 0)
        self.assertEqual(len([c for c in CALLS if c[0] == "POST"]), 1)

    def test_server_down_is_retried_next_run(self):
        self.scheduler.BASE = "http://127.0.0.1:9"
        self.assertEqual(self.scheduler.run_once(), 1)

    def test_health_follows_the_heartbeat(self):
        self.assertFalse(self.scheduler.healthy())
        self.scheduler.run_once()
        self.assertTrue(self.scheduler.healthy())
        self.scheduler.MINUTES = 2.5
        self.assertFalse(self.scheduler.healthy(now=10**12))

    def test_paused_is_healthy_without_a_heartbeat(self):
        os.environ["SLICE_TICK_PAUSED"] = "True"
        self.assertTrue(self.scheduler.healthy())
        self.assertEqual(CALLS, [])

    def test_compose_service_is_wired(self):
        compose = (ROOT / "docker-compose.yml").read_text()
        self.assertIn("slice-scheduler:", compose)
        self.assertIn("./docker/slice-scheduler:/opt/slice-scheduler:ro", compose)
        self.assertIn("OPENCODE_URL: http://opencode:4097", compose)
        self.assertIn("scheduler.py\", \"--health\"", compose)
        self.assertIn('user: "${OPENCODE_UID:-1000}:${OPENCODE_GID:-1000}"', compose)


if __name__ == "__main__":
    unittest.main()

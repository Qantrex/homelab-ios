#!/usr/bin/env python3
"""Tests for what happens when a file, a client or an upstream is not as expected: nothing may take the whole answer
down, and a source that can't be read must say so instead of looking healthy. Run from the repo root:

    python3 -m unittest -v server/test_robustness.py
"""

import http.client
import json
import os
import shutil
import socket
import subprocess
import sys
import tempfile
import threading
import time
import unittest
from unittest import mock

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)
import reference_server as rs  # noqa: E402
import sources  # noqa: E402
from sources import SourceError  # noqa: E402

rs.log = lambda msg: None
TOKEN = "test-token-0123456789abcdef"
AUTH = {"Authorization": "Bearer " + TOKEN}


def config(folder, **extra):
    return dict({"name": "t", "tokens": [TOKEN], "listen": "127.0.0.1:0", "state_dir": os.path.join(folder, "state"),
                 "cards_dir": os.path.join(folder, "cards"), "pending_dir": os.path.join(folder, "pending"),
                 "this_host": {"id": "me", "disks": []}}, **extra)


class ServerFiles:
    def setUp(self):
        self.dir = tempfile.mkdtemp()
        self.addCleanup(shutil.rmtree, self.dir, ignore_errors=True)
        for name in ("cards", "pending", "state"):
            os.mkdir(os.path.join(self.dir, name))

    def write(self, name, data):
        with open(os.path.join(self.dir, name), "wb") as fh:
            fh.write(data)

    def serve(self, **extra):
        """A running server without its collector (these tests need no host data)."""
        httpd = rs.build_server(rs.RealApp(rs.Config(config(self.dir, **extra), {})), "127.0.0.1", 0)
        threading.Thread(target=httpd.serve_forever, kwargs={"poll_interval": 0.05}, daemon=True).start()
        self.addCleanup(httpd.server_close)
        self.addCleanup(httpd.shutdown)
        return httpd.server_address[1]

    def get(self, port, path):
        conn = http.client.HTTPConnection("127.0.0.1", port, timeout=10)
        self.addCleanup(conn.close)
        conn.request("GET", path, headers=AUTH)
        resp = conn.getresponse()

        def refuse(name):
            raise AssertionError("%s is not JSON" % name)
        return resp.status, json.loads(resp.read().decode("utf-8"), parse_constant=refuse)


class OddFiles(ServerFiles, unittest.TestCase):
    def test_half_an_emoji_in_a_card_does_not_take_the_state_down(self):
        self.write("cards/a.json", b'{"id": "a", "title": "cut \\ud83d", "items": [{"title": "x"}]}')
        code, state = self.get(self.serve(), "/api/v1/state")
        self.assertEqual((code, [c["id"] for c in state["cards"]]), (200, ["a"]))
        self.assertEqual(state["cards"][0]["title"], "cut ?")

    def test_nan_in_a_card_becomes_null(self):
        self.write("cards/a.json", b'{"id": "a", "items": [{"title": "x", "progress": NaN}, {"title": "y", "progress": 1e999}]}')
        code, state = self.get(self.serve(), "/api/v1/state")
        self.assertEqual(code, 200)
        self.assertEqual([i["progress"] for i in state["cards"][0]["items"]], [None, None])

    def test_a_pending_file_with_an_odd_action_only_offers_deny(self):
        self.write("pending/p1.json", b'{"id": "p1", "action": ["restart"]}')
        self.write("pending/p2.json", b'{"id": "p2", "action": "restart"}')
        code, state = self.get(self.serve(actions={"restart": ["true"]}), "/api/v1/state")
        self.assertEqual(code, 200)
        self.assertEqual({p["id"]: sorted(p["buttons"]) for p in state["pending"]},
                         {"p1": ["deny"], "p2": ["approve", "deny"]})

    def test_a_damaged_line_in_the_chat_history_is_skipped(self):
        self.write("state/messages.jsonl", b'{"id": 1, "from": "me", "text": "a"}\n\xff\xfe\x00junk\n'
                                           b'{"id": 2, "from": "agent", "text": "b"}\n')
        code, page = self.get(self.serve(chat_command=["cat"]), "/api/v1/messages?after=0")
        self.assertEqual((code, [m["id"] for m in page["messages"]]), (200, [1, 2]))

    def test_a_message_with_half_an_emoji_does_not_break_the_chat(self):
        port = self.serve(chat_command=["cat"])
        conn = http.client.HTTPConnection("127.0.0.1", port, timeout=10)
        self.addCleanup(conn.close)
        conn.request("POST", "/api/v1/messages", b'{"text": "hi \\ud83d"}', dict(AUTH, **{"Content-Type": "application/json"}))
        self.assertEqual(conn.getresponse().status, 200)
        code, page = self.get(port, "/api/v1/messages?after=0")
        self.assertEqual((code, page["messages"][0]["text"]), (200, "hi ?"))

    def test_home_folder_in_cards_dir_and_pending_dir(self):
        self.write("cards/a.json", b'{"id": "a"}')
        self.write("pending/p1.json", b'{"id": "p1"}')
        with mock.patch.dict(os.environ, {"HOME": self.dir}):
            port = self.serve(cards_dir="~/cards", pending_dir="~/pending")
        _, state = self.get(port, "/api/v1/state")
        self.assertEqual(([c["id"] for c in state["cards"]], [p["id"] for p in state["pending"]]), (["a"], ["p1"]))


class LiveCheckSecrets(ServerFiles, unittest.TestCase):
    """scripts/check-live-api finds keys in an answer, and doesn't take a shop's link for one."""

    @unittest.skipUnless(shutil.which("bash"), "check-live-api is a bash script, the Bridge image has no bash")
    def test_a_product_name_is_no_key(self):
        links = {"shop": "sk-hynix-16-gb-ddr4-sodimm-3200", "long": "sk-computerzubehoerpaket-gebraucht",
                 "ant": "sk-ant-api03-" + "aB3_x-" * 12, "plain": "sk-" + "0z1y2x3w" * 4, "proj": "sk-proj-Ab1" + "Zz9y" * 8,
                 "lower": "sk-lf-0z1b2c3d-0a1b-0a1b-0a1b-0a1b2c3d4e5f"}
        for name, value in links.items():
            self.write("cards/%s.json" % name, json.dumps({"id": name, "title": name, "text": "x/" + value}).encode())
        res = subprocess.run([os.path.join(os.path.dirname(HERE), "scripts", "check-live-api"), "-v",
                              "http://127.0.0.1:%d" % self.serve()], env=dict(os.environ, HOMELAB_TOKEN=TOKEN),
                             capture_output=True, text=True, timeout=50)
        state = json.loads(rs.to_json({"cards": rs.load_cards(os.path.join(self.dir, "cards"))}))
        flagged = {state["cards"][int(line.split("cards[")[1].split("]")[0])]["id"]
                   for line in res.stdout.splitlines() if "looks like an API key (sk-)" in line}
        self.assertEqual(flagged, {"ant", "plain", "proj", "lower"}, res.stdout[-1500:] + res.stderr[-500:])


class RefusedBodies(ServerFiles, unittest.TestCase):
    def test_the_body_of_a_refused_request_is_never_read_as_the_next_one(self):
        """The answer comes before the body is read, so the connection has to end there."""
        port = self.serve()
        inner = b"GET /api/v1/info HTTP/1.1\r\nHost: localhost\r\nAuthorization: Bearer " + TOKEN.encode() + b"\r\n\r\n"
        for line, extra in ((b"POST /api/v1/nothing", b""), (b"POST /api/v1/state", b""), (b"DELETE /api/v1/state", b""),
                            (b"GET /api/v1/state", b""), (b"POST /api/v1/button", b"Authorization: Bearer wrong\r\n"),
                            (b"POST /elsewhere", b"")):
            with self.subTest(line=line, extra=extra), socket.create_connection(("127.0.0.1", port), timeout=5) as s:
                auth = extra or b"Authorization: Bearer " + TOKEN.encode() + b"\r\n"
                s.sendall(line + b" HTTP/1.1\r\nHost: localhost\r\n" + auth
                          + b"Content-Length: %d\r\n\r\n" % len(inner) + inner)
                got = b""
                try:
                    while True:
                        chunk = s.recv(65536)
                        if not chunk:
                            break
                        got += chunk
                except ConnectionResetError:
                    pass
                self.assertEqual(got.count(b"HTTP/1.1 "), 1, got[:400])
                self.assertIn(b"connection: close", got.lower())

    def test_a_connection_without_leftovers_stays_open(self):
        port = self.serve()
        conn = http.client.HTTPConnection("127.0.0.1", port, timeout=5)
        self.addCleanup(conn.close)
        for _ in range(2):
            conn.request("GET", "/api/v1/info", headers=AUTH)
            resp = conn.getresponse()
            resp.read()
            self.assertEqual((resp.status, resp.getheader("Connection")), (200, None))


class ConfigMistakes(unittest.TestCase):
    def test_a_wrong_number_is_named(self):
        for extra, key in (({"interval": None}, "interval"), ({"interval": "often"}, "interval"),
                           ({"thresholds": "x"}, "thresholds"), ({"thresholds": {"disk_warning": []}}, "disk_warning"),
                           ({"hosts": [{"id": "a", "check": "tcp://a:1", "timeout": None}]}, "timeout"),
                           ({"checks": [{"name": "a", "url": "tcp://a:1", "timeout": {}}]}, "timeout")):
            with self.subTest(extra=extra):
                with self.assertRaisesRegex(rs.ConfigError, key):
                    rs.Config(config("/nonexistent", **extra), {})


class Updates(unittest.TestCase):
    def test_a_failed_apt_is_not_zero_updates(self):
        cfg = rs.Config(config("/nonexistent", this_host={"id": "me", "disks": [], "updates": True}), {})
        c = rs.Collector(cfg)
        with mock.patch.object(rs.shutil, "which", return_value="/usr/bin/apt"), \
                mock.patch.object(rs.subprocess, "run") as run:
            run.return_value = subprocess.CompletedProcess([], 100, "", "E: broken lists")
            self.assertIsNone(c._upgradable())
            run.return_value = subprocess.CompletedProcess([], 0, "Listing...\na/stable 2 amd64 [upgradable from: 1]\n", "")
            self.assertIsNone(c._upgradable())
            self.assertEqual(run.call_count, 1)             # not again on every round
            now = time.time()
            with mock.patch.object(rs.time, "time", return_value=now + 700):
                self.assertEqual(c._upgradable(), 1)


class FakeFetch:
    """Answers by the start of the path."""

    def __init__(self, answers):
        self.answers = answers

    def secret(self, key="key_env"):
        return "k"

    def json(self, path, **kw):
        return next(v for k, v in self.answers if path.startswith(k))

    def __call__(self, path, **kw):
        return sources.Reply(200, {}, json.dumps(self.json(path)).encode())


class WrongShapes(unittest.TestCase):
    """A whole answer of another shape (an error object, another version) is a failed source, not an empty and healthy
    one. An odd part of an answer is still skipped (docs/BRIDGE.md, "Lenient")."""

    def refuse(self, kind, answers, **cfg):
        with self.assertRaises(SourceError):
            sources.load_type(kind).collect(dict({"name": "S", "url": "http://x"}, **cfg), FakeFetch(answers))

    def test_gatus(self):
        self.refuse("gatus", [("/", {"error": "no"})])

    def test_uptime_kuma(self):
        self.refuse("uptime-kuma", [("/api/status-page/heartbeat", {"heartbeatList": {}}), ("/", {"msg": "no"})], slug="a")
        self.refuse("uptime-kuma", [("/api/status-page/heartbeat", {"msg": "no"}), ("/", {"publicGroupList": []})], slug="a")


class CutAnswers(unittest.TestCase):
    def test_an_answer_shorter_than_its_content_length_is_an_error(self):
        srv = socket.create_server(("127.0.0.1", 0))
        self.addCleanup(srv.close)

        def answer():
            conn, _ = srv.accept()
            with conn:
                conn.recv(4096)
                conn.sendall(b"HTTP/1.1 200 OK\r\nContent-Length: 100\r\n\r\nup 1\n")

        threading.Thread(target=answer, daemon=True).start()
        fetch = sources.Fetch({"url": "http://127.0.0.1:%d" % srv.getsockname()[1], "timeout": 5}, {})
        with self.assertRaisesRegex(SourceError, "cut"):
            fetch("/metrics")


class GameServerRows(unittest.TestCase):
    def test_more_players_than_names_counts_from_the_names_shown(self):
        from sources import gameserver
        item, _ = gameserver._row({"name": "mc"}, {"info": {"online": 10, "max": 20, "names": ["ann", "bob"]}})
        self.assertTrue(item["subtitle"].endswith("ann, bob +8"), item["subtitle"])

    def test_two_names_with_the_same_letters_are_two_problems(self):
        spec = sources.parse([{"name": "G", "type": "gameserver", "timeout": 0.5, "servers": [
            {"name": n, "type": "minecraft", "host": "127.0.0.1", "port": 1, "expect_up": True}
            for n in ("mc 1", "mc-1", "ÄÖ", "ÜÄ")]}], {})[0]
        runner = sources.Runner([spec])
        runner.run_one(spec)
        problems = runner.merged()["problems"]
        self.assertEqual(len(problems), 4)
        self.assertEqual(problems[0]["id"], "G:gameserver-mc-1")


if __name__ == "__main__":
    unittest.main()

import datetime as dt
import hashlib
import importlib.util
import json
import pathlib
import sqlite3
import tempfile
import time
import types
import unittest
import uuid
from contextlib import closing
from unittest.mock import patch


RESOURCES = pathlib.Path(__file__).resolve().parents[1] / "CodexBar/Resources"


def load_module(name):
    spec = importlib.util.spec_from_file_location(name, RESOURCES / (name + ".py"))
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


probe = load_module("CodexBarProbe")
collector = load_module("UsageCollector")
hub = load_module("CodexBarHub")


class ClaudeCodexExecTests(unittest.TestCase):
    def setUp(self):
        temporary = tempfile.TemporaryDirectory()
        self.addCleanup(temporary.cleanup)
        self.root = pathlib.Path(temporary.name).resolve()
        self.home = self.root / "codex"
        self.claude = self.root / "claude"
        self.rollouts = self.home / "sessions/2026/11/30"
        self.rollouts.mkdir(parents=True)
        (self.claude / "sessions").mkdir(parents=True)
        self.now = int(time.time())
        self.state = self.home / "state_5.sqlite"
        self.history = self.home / "thread_history_1.sqlite"
        self.sql(self.state, "CREATE TABLE threads(id TEXT PRIMARY KEY, source TEXT, rollout_path TEXT, cwd TEXT, model TEXT, reasoning_effort TEXT)")
        self.sql(self.history, "CREATE TABLE thread_turns(thread_id TEXT, turn_id TEXT, status TEXT, started_at INTEGER, completed_at INTEGER, rollout_ordinal INTEGER)")
        self.tracker = probe.ClaudeCodexExecTracker()

    @staticmethod
    def sql(file, query, values=()):
        with closing(sqlite3.connect(file)) as db, db:
            db.execute(query, values)

    def rollout(self, source="exec"):
        thread, turn = str(uuid.uuid4()), str(uuid.uuid4())
        path = self.rollouts / ("rollout-2026-11-30T10-00-00-" + thread + ".jsonl")
        at = self.now - 25
        records = [
            ("session_meta", {"id": thread, "source": source, "originator": "codex_exec", "cwd": "/private/work/project"}),
            ("event_msg", {"type": "task_started", "turn_id": turn}),
            ("turn_context", {"turn_id": turn, "model": "gpt-6.2-astra", "effort": "high", "auth_mode": "chatgpt"}),
            ("response_item", {"type": "function_call", "name": "exec_command", "arguments": "private-shell-argument"}),
            ("response_item", {"type": "message", "role": "user", "content": [{"type": "input_text", "text": "private-prompt"}]}),
            ("token_usage_record", {"response_id": "private-response", "usage": {"input_tokens": 80, "cached_input_tokens": 60, "output_tokens": 7}}),
            ("event_msg", {"type": "token_count", "info": {"last_token_usage": {"output_tokens": 131}},
                           "rate_limits": {"primary": {"used_percent": 77}}})
        ]
        for typ, payload in records:
            self.append(path, typ, payload, at)
        self.sql(self.state, "INSERT INTO threads VALUES(?,?,?,?,?,?)",
                 (thread, source, str(path), "/private/work/project", "gpt-6.2-astra", "high"))
        self.sql(self.history, "INSERT INTO thread_turns VALUES(?,?,?,?,?,?)",
                 (thread, turn, "inProgress", at, None, 1))
        identifier = hashlib.sha256("\0".join(("codex", thread, turn)).encode()).hexdigest()
        return path, thread, turn, identifier

    @staticmethod
    def append(path, typ, payload, at):
        timestamp = dt.datetime.fromtimestamp(at, dt.timezone.utc).isoformat()
        with path.open("a") as stream:
            stream.write(json.dumps(dict(type=typ, timestamp=timestamp, payload=payload)) + "\n")

    def read(self, owned, at=None):
        with patch.object(probe, "owned_exec_rollouts", return_value=owned):
            return self.tracker.read(self.home, self.claude, collector, at or self.now)

    def test_independent_active_turns_emit_only_safe_live_metadata(self):
        a, b = self.rollout(), self.rollout()
        for elapsed in (0, 5):
            rows = self.read({a[0], b[0]}, self.now + elapsed)
            self.assertCountEqual([row["id"] for row in rows], [a[3], b[3]])
            for row in rows:
                self.assertTrue(hub.valid_live_task(row))
                self.assertEqual((row["state"], row["provider"], row["project"]), ("running", "codex", "project"))
                self.assertEqual(row["stage"], "processing")
                self.assertEqual(row["modelName"], "gpt-6.2-astra")
                self.assertTrue(set(row).isdisjoint({"rateLimits", "quotas", "records"}))
                wire = json.dumps(row)
                for secret in ("private-shell-argument", "private-prompt", "private-response", "/private/work", a[1], b[1], a[2], b[2]):
                    self.assertNotIn(secret, wire)

    def test_repeated_observation_does_not_change_usage_ledger(self):
        path = self.rollout()[0]
        db = collector.Database(self.root / "usage")
        self.addCleanup(db.connection.close)

        def snapshot():
            return db.connection.execute("SELECT id,payload FROM records ORDER BY id").fetchall(), db.get("quotas", "[]")

        collector.Collector(db, self.home, self.claude, ["codex"], budget=5).collect()
        before = snapshot()
        usage = [json.loads(raw) for _, raw in before[0] if json.loads(raw).get("kind") == "usage"]
        self.assertEqual([(row["input"], row["cacheRead"], row["output"]) for row in usage], [(80, 60, 7)])
        for delta in (0, 5):
            self.assertEqual(len(self.read({path}, self.now + delta)), 1)
        collector.Collector(db, self.home, self.claude, ["codex"], budget=5).collect()
        self.assertEqual(before, snapshot())

    def test_unowned_or_wrong_native_thread_cannot_start_a_task(self):
        path, thread, _, _ = self.rollout()
        self.assertEqual(self.read(set()), [])
        self.sql(self.state, "UPDATE threads SET source='cli' WHERE id=?", (thread,))
        self.assertEqual(self.read({path}), [])
        self.sql(self.state, "UPDATE threads SET source='exec', rollout_path=? WHERE id=?", (str(self.root / path.name), thread))
        self.assertEqual(self.read({path}), [])

    def test_missing_native_start_reports_inexact_elapsed(self):
        path, thread, _, identifier = self.rollout()
        self.sql(self.history, "UPDATE thread_turns SET started_at=NULL WHERE thread_id=?", (thread,))
        rows = self.read({path})
        self.assertEqual([r["id"] for r in rows], [identifier])
        self.assertFalse(rows[0]["lifecycleComplete"])
        self.assertTrue(hub.valid_live_task(rows[0]))

    def test_rollout_body_is_unnecessary_and_cannot_override_native_status(self):
        path, _, turn, identifier = self.rollout()
        path.write_bytes(b"private-truncated-rollout\n")
        self.append(path, "event_msg", {"type": "task_complete", "turn_id": turn}, self.now)
        self.assertEqual([(r["id"], r["state"]) for r in self.read({path})], [(identifier, "running")])

    def test_resumed_exec_uses_latest_native_turn(self):
        path, thread, _, _ = self.rollout()
        self.sql(self.history, "UPDATE thread_turns SET status='completed', completed_at=?", (self.now - 8,))
        resumed = str(uuid.uuid4())
        self.sql(self.history, "INSERT INTO thread_turns VALUES(?,?,?,?,?,?)",
                 (thread, resumed, "inProgress", self.now - 5, None, 2))
        identifier = hashlib.sha256("\0".join(("codex", thread, resumed)).encode()).hexdigest()
        self.assertEqual([(r["id"], r["state"]) for r in self.read({path})], [(identifier, "running")])

    def test_missing_process_does_not_fabricate_completion(self):
        path, _, _, identifier = self.rollout()
        self.assertEqual(self.read({path})[0]["id"], identifier)
        after = self.read(set(), self.now + 2)
        self.assertEqual([(r["id"], r["state"]) for r in after], [(identifier, "unknown")])
        self.assertEqual(self.read(set(), self.now + 7200), [])

    def test_native_terminal_status_applies_to_previously_seen_turn_only(self):
        for status, expected in (("completed", "completed"), ("interrupted", "ended")):
            with self.subTest(status=status):
                path, thread, turn, identifier = self.rollout()
                self.read({path})
                self.sql(self.history, "UPDATE thread_turns SET status=?, completed_at=? WHERE thread_id=? AND turn_id=?",
                         (status, self.now, thread, turn))
                rows = self.read(set(), self.now + 3)
                self.assertEqual(next(r["state"] for r in rows if r["id"] == identifier), expected)
                fresh = probe.ClaudeCodexExecTracker()
                with patch.object(probe, "owned_exec_rollouts", return_value=set()):
                    self.assertEqual(fresh.read(self.home, self.claude, collector, self.now + 3), [])

    def test_same_turn_from_shared_backend_has_precedence(self):
        path, _, _, identifier = self.rollout()
        other, _, _, other_id = self.rollout()
        shared = dict(id=identifier, provider="codex", project="project", modelName="from-shared", state="waiting",
                      startedAt=self.now - 25, updatedAt=self.now, stage="waiting-approval")
        session = probe.CodexProbeSession()
        self.addCleanup(session.close)
        with patch.object(probe, "cached_codex_tasks", return_value=([shared], True)), \
             patch.object(probe, "owned_exec_rollouts", return_value={path, other}):
            rows = session.read(self.home, collector, self.now, claude_home=self.claude)
            self.assertCountEqual([r["id"] for r in rows], [identifier, other_id])
            self.assertEqual(next(r for r in rows if r["id"] == identifier), shared)

    def test_absent_native_database_is_not_created(self):
        path, _, _, _ = self.rollout()
        self.state.unlink()
        self.history.unlink()
        self.assertEqual(self.read({path}), [])
        self.assertFalse(self.state.exists())
        self.assertFalse(self.history.exists())

    def test_linux_walk_follows_worker_children_and_requires_rollout_fd(self):
        proc = self.root / "proc"
        proc.mkdir()

        def process(pid, name, parent=1):
            entry = proc / str(pid)
            (entry / "fd").mkdir(parents=True)
            thread = entry / "task" / str(pid)
            thread.mkdir(parents=True)
            (thread / "children").write_text("")
            (entry / "comm").write_text(name + "\n")
            (entry / "cmdline").write_bytes(name.encode() + b"\x00exec\x00private-shell-argument\x00")
            (entry / "status").write_text("Name:\t" + name + "\nPPid:\t" + str(parent) + "\n")
            (entry / "stat").write_text(f"{pid} ({name}) S {parent} " + " ".join(["0"] * 48))
            return entry

        a, external = self.rollout()[0], self.rollout()[0]
        claude = process(115, "claude")
        work = claude / "task/117"
        work.mkdir()
        (work / "children").write_text("119")
        shell = process(119, "bash", 115)
        (shell / "task/119/children").write_text("125")
        child = process(125, "codex", 119)
        standalone = process(140, "codex")
        (child / "fd/13").symlink_to(a)
        (standalone / "fd/31").symlink_to(external)
        outside = self.root / "other-home" / a.name
        outside.parent.mkdir()
        outside.write_text("private-file")
        (child / "fd/14").symlink_to(outside)
        session = self.claude / "sessions/115.json"
        session.write_text(json.dumps({"pid": 115, "sessionId": str(uuid.uuid4()), "cwd": "/private/work/project", "startedAt": (self.now - 25) * 1000}))
        def owned():
            return set(probe.owned_exec_rollouts(self.home, self.claude, proc_root=proc))
        self.assertEqual(owned(), {a})
        (child / "fd/13").unlink()
        self.assertEqual(owned(), set())
        (child / "fd/13").symlink_to(a)
        (claude / "comm").write_text("bash\n")
        self.assertEqual(owned(), set())

    def test_macos_fd_lookup_is_confined_to_codex_descendants(self):
        path = self.rollout()[0]
        session = self.claude / "sessions/110.json"
        session.write_text(json.dumps({"sessionId": str(uuid.uuid4()), "pid": 110}))
        processes = b"110 1 /usr/local/bin/claude\n111 110 /bin/zsh\n120 111 /usr/local/bin/codex\n130 1 /usr/local/bin/codex\n"
        fds = types.SimpleNamespace(stdout=b"p120\nn" + str(path).encode() + b"\n")
        with patch.object(probe.sys, "platform", "darwin"), \
             patch.object(probe.subprocess, "check_output", return_value=processes), \
             patch.object(probe.subprocess, "run", return_value=fds) as lsof:
            self.assertEqual(set(probe.owned_exec_rollouts(self.home, self.claude)), {path})
            args = lsof.call_args.args[0]
            self.assertEqual(args[args.index("-p") + 1], "120")

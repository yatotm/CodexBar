import base64
import datetime as dt
import gzip
import hashlib
import json
import os
from pathlib import Path
import tempfile
import threading
import time
import unittest
import urllib.error
import urllib.request
import zlib
from unittest.mock import patch

from test_usage_gemini_and_hub import collector, hub_mod, probe_mod


class ProbeHistoryTests(unittest.TestCase):
    def setUp(self):
        root = tempfile.TemporaryDirectory()
        self.addCleanup(root.cleanup)
        self.root = Path(root.name)
        self.home = self.root / "codex"
        (self.home / "sessions").mkdir(parents=True)
        env = patch.dict(os.environ, HOME=str(self.root), CODEX_HOME=str(self.home),
                         CLAUDE_CONFIG_DIR=str(self.root / "claude"), GEMINI_CLI_HOME=str(self.root / "gemini"),
                         XDG_STATE_HOME=str(self.root / "local"))
        env.start()
        self.addCleanup(env.stop)
        self.token = "cbr_" + "x" * 40
        self.key = "a" * 64
        self.store = hub_mod.HubStore(self.root / "hub", hub_mod.hash_read_token(self.token))
        self.addCleanup(self.store.close)
        self.node = dict(id="win", name="win", enabledProviders=["codex"], signingKey=self.key, bridgeStatusLine=False)
        self.store.upsert_node(self.node)
        self.server = hub_mod.HubHTTPServer(("127.0.0.1", 0), self.store)
        thread = threading.Thread(target=self.server.serve_forever, args=(0.02,), daemon=True)
        thread.start()
        self.addCleanup(thread.join)
        self.addCleanup(self.server.server_close)
        self.addCleanup(self.server.shutdown)
        self.url = "http://127.0.0.1:" + str(self.server.server_port)
        config = self.root / "agent.json"
        config.write_text(json.dumps(dict(nodeID="win", signingKey=self.key, hubURL=self.url,
                                          enabledProviders=["codex"], bridgeStatusLine=False)))
        self.agent = probe_mod.ProbeAgent(config, self.root / "state")
        self.addCleanup(self.agent.live.close)
        self.account = collector.digest("codex-account", "test-account")
        (self.home / "auth.json").write_text(json.dumps({"auth_mode": "chatgpt",
            "tokens": {"account_id": "test-account", "access_token": "PRIVATE"}}))
        self.now = int(time.time()) - 300
        self.push = dict(protocol=2, records=[], quotas=[], liveTasks=[], probeVersion=probe_mod.PROBE_VERSION)
        self.assertNotIn("codexHistoryRequest", self.agent.send_push(json.dumps(self.push).encode()))

    def write_log(self, count):
        def row(kind, data):
            return json.dumps(dict(type=kind, timestamp=dt.datetime.fromtimestamp(self.now, dt.timezone.utc).isoformat(),
                                   payload=data)) + "\n"
        with (self.home / "sessions" / "test.jsonl").open("w") as f:
            f.write(row("session_meta", dict(id="PRIVATE", model_provider="openai", auth_mode="chatgpt")))
            f.write(row("event_msg", dict(type="thread_settings_applied", thread_settings=dict(
                auth_mode="chatgpt", model="gpt-6.3-astra", service_tier="priority"))))
            f.write(row("turn_context", dict(turn_id="turn", model="gpt-6.3-astra")))
            for i in range(count):
                f.write(row("token_usage_record", dict(response_id="PRIVATE-" + str(i), turn_id="turn",
                    usage=dict(input_tokens=2000, cached_input_tokens=1300, output_tokens=100))))
            f.write(row("event_msg", dict(type="token_count", rate_limits=dict(limit_id="codex", plan_type="pro",
                secondary=dict(window_minutes=10080, resets_at=self.now + 86400, used_percent=41)))))
            f.write(row("token_usage_record", dict(response_id="api", auth_mode="apiKey", usage=dict(input_tokens=7))))
            f.write(row("token_usage_record", dict(response_id="other", account_id="another",
                                                   auth_mode="chatgpt", usage=dict(input_tokens=13))))

    def read(self, request=None, token=None, account=None):
        data = {"nodeID": "win", "accountKey": account or self.account}
        if request:
            data["request"] = request
        req = urllib.request.Request(self.url + "/v1/codex-history", data=json.dumps(data).encode(),
                                     headers={"Authorization": "Bearer " + (token or self.token)})
        with urllib.request.build_opener(urllib.request.ProxyHandler({})).open(req, timeout=5) as res:
            raw = res.read()
            if res.headers.get("Content-Encoding") == "gzip":
                raw = gzip.decompress(raw)
            return json.loads(raw)

    def exchange(self, account=None):
        job = self.read(account=account)
        self.assertEqual(job["status"], "pending")
        request = job["request"]
        reply = self.agent.send_push(json.dumps(self.push).encode())
        self.assertEqual(reply["codexHistoryRequest"], request)
        self.agent.start_codex_history(request)
        self.agent.history_thread.join(10)
        self.assertFalse(self.agent.history_thread.is_alive())
        return self.read(request, account=account)

    def test_signed_history_preserves_fast_filters_accounts_and_reuses_blocks(self):
        self.write_log(2300)
        with patch.object(self.agent, "send_push", wraps=self.agent.send_push) as push:
            first = self.exchange()
            self.assertEqual(first["status"], "ready")
            self.assertNotIn("PRIVATE", json.dumps(first))
            self.assertNotIn("test-account", json.dumps(first))
            self.assertEqual(len(first["tokens"]["records"]), 2300)
            sample = first["tokens"]["records"][0]
            self.assertEqual(sample["speed"], "fast")
            self.assertEqual(sample["tokens"], dict(input=700, cached=1300, output=100))
            self.assertEqual(first["quota"]["windows"][0]["lastUsed"], 41)
            self.assertEqual(first["quota"]["plans"][0]["plan"], "pro")
            self.assertEqual(first["tokens"]["accountKey"], self.account)
            self.assertTrue(all(len(c.args[0]) <= hub_mod.MAX_BODY_BYTES for c in push.call_args_list))
            previous = sum("block" in json.loads(c.args[0]).get("codexHistoryPart", {}) for c in push.call_args_list)
            self.assertGreater(previous, 1)
            push.reset_mock()
            self.assertEqual(self.exchange()["tokens"]["records"], first["tokens"]["records"])
            self.assertLess(sum("block" in json.loads(c.args[0]).get("codexHistoryPart", {})
                                for c in push.call_args_list), previous)
            self.assertEqual(self.store.get_meta("revision", "0"), "0")

    def test_requires_admin_and_matching_account_before_scanning(self):
        with self.assertRaises(urllib.error.HTTPError) as err:
            self.read(token="cbw_" + "z" * 40)
        self.assertEqual(err.exception.code, 401)
        with patch.object(self.agent.collector_mod.SourceQuotaHistory, "scan", side_effect=AssertionError("不能扫描")):
            self.assertEqual(self.exchange(account="f" * 64)["status"], "mismatch")
            (self.home / "auth.json").unlink()
            self.assertEqual(self.exchange()["status"], "unavailable")

    def test_disabling_or_removing_a_node_invalidates_pending_requests(self):
        for action in ("disable", "remove", "rotate"):
            self.store.upsert_node(self.node)
            self.store.ingest_push({"id": "win"}, self.push)
            job = self.read()["request"]
            if action == "remove":
                self.store.delete_node("win")
            elif action == "rotate":
                self.store.upsert_node(dict(self.node, signingKey="b" * 64))
            else:
                self.store.upsert_node(dict(self.node, enabledProviders=["claude"]))
            self.assertFalse(self.store.accept_codex_history({"id": "win"},
                dict(accountKey=self.account, request=job, begin=True))["ok"])
            self.assertIn(self.read(job)["status"], ["expired", "disabled"])

    def test_incomplete_or_unexpected_data_is_not_delivered(self):
        job = self.read()["request"]
        def send(**values):
            return self.store.accept_codex_history({"id": "win"}, dict(accountKey=self.account, request=job, **values))
        with self.assertRaises(ValueError):
            send(order=["a" * 64])
        with self.assertRaises(ValueError):
            send(block=base64.b64encode(zlib.compress(b"x" * (hub_mod.HISTORY_BLOCK + 1))).decode())
        body = b'{"secret":"PRIVATE"}'
        send(block=base64.b64encode(zlib.compress(body)).decode())
        with self.assertRaises(ValueError):
            send(order=[hashlib.sha256(body).hexdigest()])
        self.assertEqual(self.read(job)["status"], "pending")
        self.assertEqual(self.exchange()["status"], "ready")

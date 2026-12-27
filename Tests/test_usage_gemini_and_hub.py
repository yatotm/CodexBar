import base64
import datetime as dt
import hashlib
import importlib.util
import io
import json
import os
import pathlib
import sqlite3
import subprocess
import sys
import tempfile
import threading
import time
import unittest
import urllib.error
import urllib.request
from unittest.mock import Mock, patch

ROOT = pathlib.Path(__file__).resolve().parents[1]
sys.dont_write_bytecode = True

COLLECTOR_SPEC = importlib.util.spec_from_file_location("UsageCollector", ROOT / "CodexBar/Resources/UsageCollector.py")
collector = importlib.util.module_from_spec(COLLECTOR_SPEC)
COLLECTOR_SPEC.loader.exec_module(collector)

HUB_SPEC = importlib.util.spec_from_file_location("CodexBarHub", ROOT / "CodexBar/Resources/CodexBarHub.py")
hub_mod = importlib.util.module_from_spec(HUB_SPEC)
HUB_SPEC.loader.exec_module(hub_mod)

PROBE_SPEC = importlib.util.spec_from_file_location("CodexBarProbe", ROOT / "CodexBar/Resources/CodexBarProbe.py")
probe_mod = importlib.util.module_from_spec(PROBE_SPEC)
PROBE_SPEC.loader.exec_module(probe_mod)


class GeminiAndHubTests(unittest.TestCase):
    def test_fresh_verified_gemini_quota_can_restore_an_earlier_deadline(self):
        home = self.root / "active-quota"
        ledger = collector.GeminiValuationLedger(self.root / "state", home, 2)
        self.addCleanup(ledger.connection.close)
        now = time.time()

        def receipt(at, used, reset):
            return {"provider": "gemini", "observedAt": at, "accountKey": "a" * 64, "windows": [
                {"name": "5h", "usedPercent": 10, "resetsAt": int(now) + 3600},
                {"name": "7d", "usedPercent": used, "resetsAt": reset}
            ]}

        alternate = receipt(now - 15, 6.76, int(now) + 4 * 86400)
        resumed = receipt(now, 82.19, int(now) + 3 * 86400)
        self.assertTrue(ledger.record_active_quota(alternate))
        self.assertTrue(ledger.record_active_quota(resumed))
        self.assertFalse(ledger.record_active_quota(alternate))
        self.assertEqual(ledger.connection.execute("SELECT COUNT(*) FROM samples").fetchone()[0], 2)
        live = json.loads((home / "codexbar-usage/live-state.json").read_bytes())
        self.assertEqual(live["latestQuota"], resumed)

    def test_local_active_quota_persists_without_statusline_or_usage_records(self):
        home = self.root / "unbridged"
        directory = self.root / "local-state"
        ledger = collector.GeminiValuationLedger(directory, home, 2)
        self.addCleanup(ledger.connection.close)
        now = time.time()
        account = "a" * 64
        weekly = {"name": "7d", "usedPercent": 76.54321, "resetsAt": int(now) + 7200}
        five = {"name": "5h", "usedPercent": 3.14159, "resetsAt": int(now) + 3600}
        sample = {"provider": "gemini", "observedAt": now, "windows": [five, weekly], "accountKey": account}
        self.assertTrue(ledger.record_active_quota(sample))
        self.assertTrue(ledger.record_active_quota(sample))
        saved = json.loads((home / "codexbar-usage/live-state.json").read_bytes())
        self.assertEqual(saved["tasks"], {})
        self.assertEqual(saved["activeAccount"], account)
        self.assertEqual(saved["latestQuota"], sample)
        self.assertFalse((home / "settings.json").exists())
        self.assertFalse((directory / "usage-v1.sqlite").exists())
        evidence = ledger.export()
        self.assertEqual((evidence["accountKey"], evidence["records"]), (account, []))
        self.assertEqual(len(evidence["windows"]), 1)
        self.assertAlmostEqual(evidence["windows"][0]["lastUsed"], weekly["usedPercent"])
        self.assertEqual(ledger.connection.execute("SELECT COUNT(*) FROM samples").fetchone()[0], 1)
        _, _, owners, known = collector.load_gemini_account_context(home, ledger_path=directory / ledger.filename)
        self.assertEqual(owners, {})
        self.assertEqual(known, {account})

        self.assertFalse(ledger.record_active_quota(dict(sample, windows=[weekly], observedAt=now + 0.1)))
        other = "b" * 64
        self.assertTrue(ledger.record_active_quota(dict(sample, accountKey=other, observedAt=now + 0.2)))
        self.assertFalse(ledger.record_active_quota(dict(sample, observedAt=now - 1)))
        self.assertEqual(ledger.export()["accountKey"], other)
        self.assertEqual(ledger.connection.execute("SELECT COUNT(*) FROM samples").fetchone()[0], 2)
        with self.assertRaises(ValueError):
            ledger.record_active_quota(dict(sample, accountKey="unverified"))
        with self.assertRaises(ValueError):
            ledger.record_active_quota(dict(sample, windows=[dict(weekly, resetsAt=0)]))

    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.root = pathlib.Path(self.temp.name)
        # 渠道切换会同时对账未启用的桥接, 所有默认目录也必须位于测试目录
        paths = patch.dict(os.environ, {
            "HOME": str(self.root),
            "CODEX_HOME": str(self.root / "codex"),
            "CLAUDE_CONFIG_DIR": str(self.root / "claude"),
            "GEMINI_CLI_HOME": str(self.root / "gemini"),
            "XDG_CONFIG_HOME": str(self.root / "config"),
            "XDG_DATA_HOME": str(self.root / "share"),
            "XDG_STATE_HOME": str(self.root / "state-home"),
            "PYTHONDONTWRITEBYTECODE": "1"
        })
        paths.start()
        self.addCleanup(paths.stop)
        for key in list(os.environ):
            if key.lower() in ("http_proxy", "https_proxy", "all_proxy"):
                os.environ.pop(key)
        self.codex = self.root / "codex"
        self.claude = self.root / "claude"
        self.gemini = self.root / "gemini"
        (self.codex / "sessions").mkdir(parents=True)
        (self.claude / "projects").mkdir(parents=True)
        (self.gemini / "brain").mkdir(parents=True)
        self.now = dt.datetime.now(dt.timezone.utc) - dt.timedelta(minutes=2)

    def tearDown(self):
        self.temp.cleanup()

    def create_gemini_summary_db(self, cid, workspace_uri, parent_id="", status="CASCADE_RUN_STATUS_IDLE"):
        db_path = self.gemini / "conversation_summaries.db"
        conn = sqlite3.connect(str(db_path))
        conn.execute("""
            CREATE TABLE IF NOT EXISTS conversation_summaries (
                conversation_id TEXT PRIMARY KEY,
                workspace_uris TEXT NOT NULL,
                status TEXT NOT NULL DEFAULT '',
                parent_conversation_id TEXT NOT NULL DEFAULT '',
                nesting_depth INTEGER NOT NULL DEFAULT 0,
                last_modified_time TEXT NOT NULL DEFAULT ''
            )
        """)
        conn.execute(
            "INSERT OR REPLACE INTO conversation_summaries VALUES(?, ?, ?, ?, ?, ?)",
            (cid, json.dumps([workspace_uri]), status, parent_id, 1 if parent_id else 0, self.now.isoformat())
        )
        conn.commit()
        conn.close()

    def write_gemini_transcript(self, cid, rows):
        logs_dir = self.gemini / "brain" / cid / ".system_generated/logs"
        logs_dir.mkdir(parents=True, exist_ok=True)
        path = logs_dir / "transcript.jsonl"
        with path.open("w") as f:
            for item in rows:
                f.write(json.dumps(item) + "\n")
        return path

    def test_claude_cards_survive_redraws_daily_compaction_and_probe_transfer(self):
        reset = 604800
        samples = [
            ("a", 100, 0), ("a", 1000, 50), ("b", 1500, 50),
            ("a", 2000, 0), ("b", 2150, 50), ("a", 2200, 1), ("a", 2500, 17),
            ("a", 3000, 0), ("a", 3300, 1), ("a", 3500, 7),
        ]
        rows = [(s, reset, at, used) for s, at, used in samples]
        window, = collector.ClaudeWeeklyLedger.build_windows(rows, preserve_resets=True)
        self.assertTrue(window["decreased"])
        self.assertEqual(window["lastUsed"], 7)
        self.assertNotIn({"at": 2150, "used": 50}, window["observations"])
        large = dict(window, decreased=False, observations=[{"at": i, "used": 3} for i in range(4000)])
        compact = probe_mod.wire_windows([large, window], preserve_resets=True)[-1]
        self.assertEqual([p["at"] for p in compact["observations"] if p["used"] == 0], [100, 2000, 3000])
        self.assertEqual(collector.ClaudeWeeklyLedger.quota_reset_times(
            [("a", reset, p["at"], p["used"]) for p in compact["observations"]]), [2000, 3000])
        rebound = [("a", reset, t, v) for t, v in [(10, 50), (40, 0), (70, 1), (100, 50)]]
        self.assertEqual(collector.ClaudeWeeklyLedger.quota_reset_times(rebound), [])
        self.assertFalse(collector.ClaudeWeeklyLedger.build_windows(rebound, preserve_resets=True)[0]["decreased"])

    def test_gemini_transcript_parsing_and_cache_accounting(self):
        cid = "897555b6-9af4-49a0-963f-fd00c05a1c7b"
        sub_cid = "11111111-2222-3333-4444-555555555555"
        self.create_gemini_summary_db(cid, "file:///Users/demo/MyRepo")
        self.create_gemini_summary_db(sub_cid, "file:///Users/demo/MyRepo", parent_id=cid)
        t0 = self.now
        t1 = self.now + dt.timedelta(seconds=12)
        t2 = self.now + dt.timedelta(seconds=25)
        self.write_gemini_transcript(cid, [
            {"step_index": 0, "source": "USER_EXPLICIT", "type": "USER_INPUT",
             "created_at": t0.isoformat(), "content": "SECRET_PROMPT <USER_SETTINGS_CHANGE>Model Selection` from None to Gemini 4 Neon (XHigh)."},
            {"step_index": 1, "source": "MODEL", "type": "PLANNER_RESPONSE",
             "created_at": t1.isoformat(), "model": "gemini-4-neon-xhigh",
             "input_tokens": 12000, "cache_read_tokens": 30000, "output_tokens": 800,
             "content": "SECRET_REPLY", "tool_calls": [{"id": "tc_1", "name": "read_file"}, {"id": "tc_2", "name": "run_command"}]},
            {"step_index": 2, "source": "SYSTEM", "type": "CHECKPOINT",
             "created_at": t2.isoformat(), "input_tokens": 1000, "cache_read_tokens": 5000, "output_tokens": 200,
             "content": "COMPACT_SUMMARY"}
        ])
        self.write_gemini_transcript(sub_cid, [
            {"step_index": 0, "source": "MODEL", "type": "PLANNER_RESPONSE",
             "created_at": t1.isoformat(), "model": "gemini-4-hydrogen-xhigh",
             "input_tokens": 500, "cache_read_tokens": 100, "output_tokens": 50}
        ])

        db = collector.Database(self.root / "state")
        try:
            col = collector.Collector(db, self.codex, self.claude, ["gemini"], budget=10, gemini_home=self.gemini)
            col.collect()
            exported = db.export("", 0, 100, ["gemini"])
        finally:
            db.connection.close()

        raw_dump = json.dumps(exported)
        self.assertNotIn("SECRET_PROMPT", raw_dump)
        self.assertNotIn("SECRET_REPLY", raw_dump)
        self.assertNotIn(cid, raw_dump)

        usage_rows = [r for r in exported["records"] if r["kind"] == "usage"]
        self.assertEqual(len(usage_rows), 3)
        self.assertEqual(sum(r["input"] for r in usage_rows), 13500)
        self.assertEqual(sum(r["cacheRead"] for r in usage_rows), 35100)
        self.assertEqual(sum(r["output"] for r in usage_rows), 1050)
        self.assertTrue(all(r["project"] == "MyRepo" for r in usage_rows))
        self.assertTrue(all(r["auth"] == "oauth" for r in usage_rows))
        self.assertEqual(sum(r["turns"] for r in exported["records"] if r["kind"] == "turn"), 1)
        self.assertEqual(sum(r["tools"] for r in exported["records"] if r["kind"] == "tool"), 2)
        self.assertEqual(sum(r["compactions"] for r in exported["records"] if r["kind"] == "compaction"), 1)
        self.assertEqual(sum(r["subagents"] for r in exported["records"] if r["kind"] == "subagent"), 1)
        durations = [r["durationMs"] for r in exported["records"] if r["kind"] == "duration"]
        self.assertEqual(durations, [12000])

    def test_gemini_statusline_bridge_supports_both_default_and_custom_scripts(self):
        # 1. 未配置 statusLine 的默认状态栏模式: 启用 stack_with_default 且无额外 stdout
        collector.configure_gemini(self.gemini)
        settings_path = self.gemini / "settings.json"
        installed_default = json.loads(settings_path.read_text())
        self.assertTrue(installed_default["statusLine"]["stack_with_default"])
        reset_5h = int(time.time()) + 7200
        reset_7d = int(time.time()) + 5 * 86400
        stdin_payload = json.dumps({
            "conversation_id": "conv-123",
            "cwd": "/tmp/DemoProj",
            "model": {"id": "gemini-4-neon-xhigh", "effort": "xhigh"},
            "agent_state": "reviewing",
            "tool_confirmation_pending": True,
            "plan_tier": "Pro",
            "email": "private-user@example.com",
            "quota": {
                "gemini-5h": {"remaining_fraction": 0.75, "reset_in_seconds": 7200},
                "gemini-weekly": {"remaining_fraction": 0.60, "reset_time": dt.datetime.fromtimestamp(reset_7d, dt.timezone.utc).isoformat()},
                "3p-weekly": {"remaining_fraction": 0.10, "reset_in_seconds": 99999}
            }
        }).encode()
        res = subprocess.run(installed_default["statusLine"]["command"], shell=True, input=stdin_payload, capture_output=True)
        self.assertEqual(res.returncode, 0)
        self.assertEqual(res.stdout, b"")

        # 模拟 agy 启动时规范化 settings.json 移除默认 type 字段后仍能正常卸载还原
        normalized = {"statusLine": {"command": installed_default["statusLine"]["command"], "stack_with_default": True}}
        settings_path.write_text(json.dumps(normalized))
        collector.configure_gemini(self.gemini, uninstall=True)
        self.assertNotIn("statusLine", json.loads(settings_path.read_text()))

        # 2. 已有自定义 statusline.sh: 无感包裹并原样输出与透传退出码
        original_custom = {"model": "Gemini 4 Neon", "statusLine": {"type": "command", "command": "cat; exit 3"}}
        settings_path.write_text(json.dumps(original_custom))
        collector.configure_gemini(self.gemini)
        wrapped = json.loads(settings_path.read_text())
        res2 = subprocess.run(wrapped["statusLine"]["command"], shell=True, input=stdin_payload, capture_output=True)
        self.assertEqual(res2.stdout, stdin_payload)
        self.assertEqual(res2.returncode, 3)

        # 验证仅采集 gemini-5h 与 gemini-weekly, 过滤 3p 桶与敏感邮箱
        db = collector.Database(self.root / "state2")
        try:
            col = collector.Collector(db, self.codex, self.claude, ["gemini"], budget=10, gemini_home=self.gemini)
            col.collect()
            exported = db.export("", 0, 100, ["gemini"])
        finally:
            db.connection.close()
        self.assertNotIn("private-user@example.com", json.dumps(exported))
        self.assertEqual(exported.get("geminiPlan"), "Pro")
        quotas = exported["quotas"]
        self.assertEqual(len(quotas), 1)
        win_map = {w["name"]: w for w in quotas[0]["windows"]}
        self.assertEqual(set(win_map.keys()), {"5h", "7d"})
        self.assertAlmostEqual(win_map["5h"]["usedPercent"], 25.0, places=1)
        self.assertAlmostEqual(win_map["7d"]["usedPercent"], 40.0, places=1)
        self.assertAlmostEqual(win_map["7d"]["resetsAt"], reset_7d, delta=2)

        collector.configure_gemini(self.gemini, uninstall=True)
        self.assertEqual(json.loads(settings_path.read_text()), original_custom)

    def test_windows_probe_collects_logs_without_unix_services_or_process_signals(self):
        token = "cbw_" + "a" * 48
        data = self.root / "本机 数据"
        extra = [dict(provider="codex", path=r"D:\项目 A\API", isAPIOnly=True)]
        encoded = base64.b64encode(json.dumps(extra, ensure_ascii=False).encode()).decode()
        args = probe_mod.build_arg_parser().parse_args([
            "install", "--hub", "https://example.invalid", "--node=win", "--providers=codex",
            "--token-stdin", "--codex-home", str(self.codex), "--additional-dirs-base64", encoded, "--no-service"
        ])
        row = dict(timestamp=self.now.isoformat(), type="token_usage_record",
                   payload=dict(response_id="request", usage=dict(input_tokens=30, output_tokens=5)))
        (self.codex / "sessions/rollout.jsonl").write_text((json.dumps(row) + "\n") * 2)
        with patch.object(sys, "platform", "win32"), patch.dict(sys.modules, msvcrt=Mock()), \
             patch.dict(os.environ, LOCALAPPDATA=str(data), CODEXBAR_TOKEN="old"), \
             patch.object(sys, "stdin", io.StringIO(token + "\n")), patch.object(sys, "stdout", io.StringIO()), \
             patch.object(os, "kill", side_effect=AssertionError("禁止向 Windows 进程发信号")):
            probe_mod.install_probe(args)
            config = data / "CodexBarProbe/config.json"
            self.assertNotIn(token, config.read_text())
            self.assertEqual(json.loads(config.with_suffix(".dirs.json").read_bytes()), extra)
            agent = probe_mod.ProbeAgent()
            self.assertEqual(agent.config["signingKey"], probe_mod.derive_signing_key(token))
            agent._save_config_updates(["codex"], True)
            self.assertFalse(agent.config["bridgeStatusLine"])
            self.assertFalse(probe_mod.pid_alive(123))
            self.assertEqual(agent.live.read(["codex", "claude", "gemini"]), [])
            agent.run_usage_scan()
            agent.run_usage_scan()
            db = collector.Database(agent.state_dir / "usage", writable=False)
            try:
                record, = db.export("", 0, 100)["records"]
                self.assertEqual((record["input"], record["output"]), (30, 5))
            finally:
                db.connection.close()
            for invalid in ("D:relative", "/unix", r"\\server\share"):
                with self.assertRaises(ValueError):
                    collector.validate_additional_dirs([dict(provider="codex", path=invalid)])

    def test_windows_logon_task_uses_current_user_and_never_inherits_install_token(self):
        (self.root / "pythonw.exe").touch()
        script = self.root / "路径 '$Env/probe.py"
        with patch.object(sys, "platform", "win32"), patch.object(sys, "executable", str(self.root / "python.exe")), \
             patch.dict(os.environ, SYSTEMROOT=str(self.root), CODEXBAR_TOKEN="private"), patch.object(subprocess, "run") as run:
            probe_mod.install_service_files(script, self.root / "config.json")
            args, kwargs = run.call_args
            self.assertNotIn("CODEXBAR_TOKEN", kwargs["env"])
            self.assertIn(str(script.resolve()), kwargs["env"]["CODEXBAR_PROBE_ARGS"])
            self.assertNotIn(str(script), args[0][-1])
            self.assertIn("-LogonType Interactive -RunLevel Limited", args[0][-1])
            self.assertIn("Start-ScheduledTask", args[0][-1])
            probe_mod.uninstall_service_files()
            self.assertIn("Unregister-ScheduledTask", run.call_args.args[0][-1])

    def test_probe_keeps_independent_codex_sessions_and_merges_duplicate_turns(self):
        cfg = self.root / "node.json"
        cfg.write_text(json.dumps(dict(hubURL="http://local.invalid", nodeID="test", signingKey="a" * 64,
                                       enabledProviders=["codex"], bridgeStatusLine=False, codexHome=str(self.codex))))
        extra = (self.root / "api-only").resolve()
        (extra / "archived_sessions").mkdir(parents=True)
        alias = self.root / "alias"
        alias.symlink_to(extra, target_is_directory=True)
        sidecar = cfg.with_suffix(".api-homes.json")
        sidecar.write_text(json.dumps([str(self.codex), str(alias), "relative", "~/api-only"]))
        with patch.dict(os.environ, HOME=str(self.root)), patch.object(sys, "stderr", new_callable=io.StringIO):
            agent = probe_mod.ProbeAgent(cfg, self.root / "probe-state")
        self.assertEqual(agent.live.api_homes, {extra})
        self.assertIn("codex", probe_mod.detect_installed_providers(dict(agent.live.roots, codex=(self.root / "missing", extra))))
        now = time.time()
        duplicate, independent = "1" * 64, "2" * 64
        oauth = dict(id=duplicate, provider="codex", project="OAuth", state="running", startedAt=now-20, updatedAt=now-10)
        api_copy = dict(oauth, state="unknown", project="API", updatedAt=now)
        api = dict(oauth, id=independent, state="waiting", project="API", hasBlockingInputRequest=True)
        connections = {}
        offline = False

        def read(session, home, collector_module, at, claude_home):
            self.assertIsNone(claude_home)
            if home == extra and offline:
                raise OSError("source unavailable")
            if not session.rpc:
                connections[home] = session.rpc = Mock()
            return [oauth] if home == self.codex else [api_copy, api]

        with patch.object(probe_mod.CodexProbeSession, "collect_tasks", autospec=True, side_effect=read):
            first = {t["id"]: t for t in agent.live.read(agent.config["enabledProviders"])}
            self.assertEqual(first, {duplicate: oauth, independent: api})
            self.assertIsNot(agent.live.codex_sessions[self.codex], agent.live.codex_sessions[extra])
            offline = True
            second = {t["id"]: t for t in agent.live.read(agent.config["enabledProviders"])}
            self.assertEqual(second[duplicate], oauth)
            self.assertEqual(second[independent]["state"], "unknown")
            self.assertFalse(second[independent]["hasBlockingInputRequest"])
            self.assertFalse(second[independent]["lifecycleComplete"])
            connections[extra].close.assert_called_once()
            connections[self.codex].close.assert_not_called()
            agent._save_config_updates([], False)
            connections[self.codex].close.assert_called_once()
            self.assertFalse(agent.live.codex_sessions)
            self.assertEqual(agent.live.read(agent.config["enabledProviders"]), [])
            agent._save_config_updates(["codex"], False)
            offline = False
            self.assertEqual(len(agent.live.read(agent.config["enabledProviders"])), 2)
            agent.live.close()
            self.assertTrue(sidecar.is_file())
            for connection in connections.values():
                connection.close.assert_called_once()

        sidecar.write_text("invalid")
        with patch.object(sys, "stderr", new_callable=io.StringIO):
            self.assertEqual(probe_mod.configured_codex_api_homes(cfg, self.codex), ())

    def test_install_sh_replaces_all_directories_and_preserves_legacy_reinstalls(self):
        store = hub_mod.HubStore(self.root / "hub", read_token_hash=hub_mod.hash_read_token("cbr_" + "a"*40))
        server = hub_mod.HubHTTPServer(("127.0.0.1", 0), store)
        thread = threading.Thread(target=server.serve_forever, daemon=True)
        thread.start()
        self.addCleanup(store.close)
        self.addCleanup(thread.join)
        self.addCleanup(server.server_close)
        self.addCleanup(server.shutdown)
        hub = f"http://127.0.0.1:{server.server_address[1]}"
        with urllib.request.urlopen(hub + "/install.sh") as response:
            script = response.read()
        cfg = self.root / "probe/config.json"
        cfg.parent.mkdir()
        sidecar = cfg.with_suffix(".dirs.json")
        legacy = cfg.with_suffix(".api-homes.json")
        legacy_home = self.root / "original api"
        legacy.write_text(json.dumps([str(legacy_home)]))
        unusual = self.root / "任意 '账号' $(touch injected) \\ 目录"
        cc = self.root / "Claude B"
        gemini = self.root / "Gemini B"
        missing = self.root / "not installed"
        original = {"type": "command", "command": "printf original"}
        for home in (cc, gemini):
            home.mkdir()
            (home / "settings.json").write_text(json.dumps({"statusLine": original}))
        entries = [dict(provider="codex", path=str(unusual), isAPIOnly=True),
                   dict(provider="codex", path=str(self.root / "ordinary")),
                   dict(provider="claude", path=str(cc)), dict(provider="claude", path=str(missing)),
                   dict(provider="gemini", path=str(gemini))]
        args = ["/bin/sh", "-s", "--", "--hub", hub, "--node", "test", "--providers", "codex,claude,gemini",
                "--config", str(cfg), "--codex-home", str(self.codex), "--claude-home", str(self.claude),
                "--gemini-home", str(self.gemini), "--no-service"]
        env = dict(os.environ, CODEXBAR_TOKEN="cbw_" + "a"*40, HOME=str(self.root))
        def install(*extra, ok=True):
            result = subprocess.run(args + list(extra), input=script, env=env, cwd=self.root, capture_output=True, timeout=20)
            self.assertEqual(result.returncode == 0, ok, result.stderr.decode()[-700:])
            return result.stdout
        install()
        self.assertEqual(json.loads(sidecar.read_bytes()), [dict(provider="codex", path=str(legacy_home.resolve()), isAPIOnly=True)])
        output = install("--additional-dirs", json.dumps(entries, ensure_ascii=False))
        self.assertNotIn(str(unusual).encode(), output)
        self.assertFalse((self.root / "injected").exists())
        self.assertEqual(json.loads(legacy.read_bytes()), [str(unusual)])
        for home in (cc, gemini):
            self.assertTrue((home / "codexbar-usage/installation.json").is_file())
        self.assertFalse(missing.exists())
        self.assertEqual(sidecar.stat().st_mode & 0o777, 0o600)
        installed = self.root / "share/codexbar-probe/probe.py"
        store.upsert_node(dict(id="test", name="test", signingKey=hub_mod.derive_signing_key(env["CODEXBAR_TOKEN"]),
                               enabled=True, enabledProviders=list(probe_mod.VALID_PROVIDERS), bridgeStatusLine=True))
        stamp = self.now.isoformat()
        def write_rows(path, rows):
            path.parent.mkdir(parents=True, exist_ok=True)
            path.write_text("".join(json.dumps(row) + "\n" for row in rows))
        write_rows(unusual / "sessions/request.jsonl", [
            dict(timestamp=stamp, type="session_meta", payload={"id": "new-codex"}),
            dict(timestamp=stamp, type="token_usage_record", payload={"response_id": "request", "usage": {"input_tokens": 12}})
        ])
        write_rows(cc / "projects/demo/msg.jsonl", [
            dict(timestamp=stamp, type="assistant", sessionId="new-claude", message={
                "id": "msg", "model": "claude-test", "content": [], "usage": {"input_tokens": 13}
            })
        ])
        write_rows(gemini / "brain/11111111-bbbb-cccc-dddd-eeeeeeeeeeee/.system_generated/logs/transcript.jsonl", [
            dict(step_index=1, type="PLANNER_RESPONSE", model="gemini-test", input_tokens=14, created_at=stamp)
        ])
        subprocess.run([sys.executable, "-B", str(installed), "once", "--config", str(cfg)], env=env, check=True, capture_output=True)
        pushed = store.pull("", 0, 100)
        rows = [r for r in pushed["records"] if r["kind"] == "usage"]
        self.assertCountEqual([(r["provider"], r["input"]) for r in rows], [("codex", 12), ("claude", 13), ("gemini", 14)])
        self.assertTrue(all(r["subscriptionEligible"] is False for r in rows))
        self.assertEqual(next(r["auth"] for r in rows if r["provider"] == "codex"), "api")
        self.assertEqual(pushed["geminiValuation"]["records"], [])
        for path in (cc, unusual, gemini):
            self.assertNotIn(str(path), json.dumps(pushed, ensure_ascii=False))
        before = {p: p.read_bytes() for p in (cfg, sidecar, legacy, installed)}
        install("--additional-dirs", '[{"provider":"claude","path":"relative"}]', ok=False)
        self.assertTrue(all(p.read_bytes() == data for p, data in before.items()))
        install()
        self.assertTrue(all(p.read_bytes() == data for p, data in before.items()))
        install("--additional-dirs", "[]")
        self.assertEqual(json.loads(sidecar.read_bytes()), [])
        self.assertEqual(json.loads(legacy.read_bytes()), [])
        self.assertTrue((self.claude / "codexbar-usage/installation.json").is_file())
        for home in (cc, gemini):
            self.assertFalse((home / "codexbar-usage/installation.json").exists())
            self.assertEqual(json.loads((home / "settings.json").read_bytes())["statusLine"], original)

    def test_read_local_and_probe_tasks_with_per_home_state_and_primary_quota(self):
        primary = dict(codex=self.codex, claude=self.claude, gemini=self.gemini)
        entries = [dict(provider=p, path=str(self.root / (p + " other"))) for p in primary]
        extra = {p: (self.root / (p + " other")).resolve() for p in primary}
        reader = probe_mod.LiveTaskReader(collector, primary, entries, self.root / "usage")
        self.addCleanup(reader.close)
        now = time.time()
        duplicate, cc_id, gem_id, code_id = (s * 64 for s in "abcd")
        def row(key, provider, state, updated):
            return dict(id=key, provider=provider, state=state, project="fixture", startedAt=now-40, updatedAt=updated)
        def claude(home, col, at, clock):
            clock["read"] = clock.get("read", 0) + 1
            return ([row(duplicate, "claude", "unknown", now)] if home == self.claude
                    else [row(duplicate, "claude", "running", now-1), row(cc_id, "claude", "waiting", now)])
        def gem(home, col, at, observed=None):
            if home == self.gemini:
                raise OSError("temporarily unavailable")
            return [row(gem_id, "gemini", "running", now)]
        def codex(_, home, col, at, claude_home):
            self.assertEqual(home, extra["codex"])
            return [row(code_id, "codex", "waiting", now-10)]
        extra_state = extra["gemini"] / "codexbar-usage"
        extra_state.mkdir(parents=True)
        (extra_state / "live-state.json").write_text(json.dumps({"activeAccount": "e"*64, "latestQuota": {
            "provider": "gemini", "accountKey": "e"*64, "observedAt": now, "windows": [{"name": "7d", "usedPercent": 80}]
        }}))
        with patch.object(probe_mod, "read_claude_live_tasks", side_effect=claude), \
             patch.object(probe_mod, "read_gemini_live_tasks", side_effect=gem), \
             patch.object(probe_mod.CodexProbeSession, "read", autospec=True, side_effect=codex):
            snapshot = reader.read_local_snapshot(["codex", "claude", "gemini"])
            self.assertIsNone(snapshot["geminiAccountKey"])
            self.assertEqual(snapshot["quotas"], [])
            states = {item["id"]: item["state"] for item in snapshot["tasks"]}
            self.assertEqual(states, {duplicate: "running", cc_id: "waiting", gem_id: "running", code_id: "waiting"})
            self.assertEqual(len(snapshot["tasks"]), len(states))
            self.assertEqual(reader.claude_clocks, {str(self.claude): {"read": 1}, str(extra["claude"]): {"read": 1}})
            single = reader.read(["gemini"], now=now)
            self.assertEqual([item["id"] for item in single], [gem_id])
            self.assertEqual(reader.codex_sessions, {})

    def test_hub_preserves_extra_role_from_old_writers_and_replaces_it_from_primary_evidence(self):
        store = hub_mod.HubStore(self.root / "hub", read_token_hash=hub_mod.hash_read_token("cbr_" + "a"*40))
        self.addCleanup(store.close)
        node = dict(id="mine", name="machine", signingKey="a"*64, enabled=True, enabledProviders=["gemini"])
        store.upsert_node(node)
        at = time.time()
        acc = "b"*64
        base = dict.fromkeys(collector.COUNTERS, 0)
        base.update(id="c"*64, provider="gemini", kind="usage", state="", auth="oauth", day=self.now.date().isoformat(),
                    session="d"*64, model="gemini-4-carbon", project="fixture", observedAt=at, accountKey=acc)
        self.assertFalse(hub_mod.valid_record(dict(base, subscriptionEligible=1)))
        self.assertFalse(hub_mod.valid_record(dict(base, subscriptionEligible="false")))
        def emit(count, **role):
            store.ingest_push(node, dict(records=[dict(base, input=count, **role)], quotas=[], liveTasks=[], geminiAccountKey=acc))
            result = store.pull("", 0, 10)
            records = result["records"]
            self.assertEqual(len(records), 1)
            return records[0], result["geminiValuation"]["records"]
        old, evidence = emit(120)
        self.assertEqual(len(evidence), 1)
        extra, evidence = emit(100, subscriptionEligible=False)
        self.assertIs(extra["subscriptionEligible"], False)
        self.assertNotIn("accountKey", extra)
        self.assertEqual(evidence, [])
        extra, evidence = emit(150)
        self.assertIs(extra["subscriptionEligible"], False)
        self.assertEqual(evidence, [])
        primary, evidence = emit(15, subscriptionEligible=True)
        self.assertTrue(primary["subscriptionEligible"])
        self.assertEqual(primary["input"], 15)
        self.assertEqual(evidence[0]["tokens"]["input"], 15)

    def test_probe_can_remove_a_directory_api_fallback_without_changing_its_role(self):
        store = hub_mod.HubStore(self.root / "scope", read_token_hash=hub_mod.hash_read_token("cbr_" + "a"*40))
        self.addCleanup(store.close)
        node = dict(id="mine", name="machine", signingKey="a"*64, enabled=True, enabledProviders=["codex"])
        store.upsert_node(node)
        base = dict.fromkeys(collector.COUNTERS, 0)
        base.update(id="c"*64, provider="codex", kind="usage", state="", day=self.now.date().isoformat(),
                    session="d"*64, model="gpt", project="fixture", observedAt=time.time())
        def auth(mode, **flags):
            store.ingest_push(node, dict(records=[dict(base, auth=mode, **flags)], quotas=[], liveTasks=[]))
            return store.pull("", 0, 10)["records"][0]["auth"]
        self.assertEqual(auth("api", subscriptionEligible=False), "api")
        self.assertEqual(auth("unknown"), "api")
        self.assertEqual(auth("unknown", subscriptionEligible=False), "unknown")

    def test_direct_codex_events_survive_disconnect_and_retry_per_home(self):
        cfg = self.root / "events.json"
        cfg.write_text(json.dumps(dict(hubURL="http://local.invalid", nodeID="test", signingKey="a" * 64,
                                       enabledProviders=["codex"], bridgeStatusLine=False, codexHome=str(self.codex))))
        api_home = self.root / "api"
        cfg.with_suffix(".api-homes.json").write_text(json.dumps([str(api_home)]))
        agent = probe_mod.ProbeAgent(cfg, self.root / "probe-state")
        self.addCleanup(agent.live.close)
        self.assertEqual(agent.homes["claude"], self.claude)
        self.assertEqual(agent.homes["gemini"], self.gemini)
        shared = probe_mod.probe_module("SharedCodexCollector", None)
        now = time.time() - 5
        streams = {"codex": [], "api": []}
        def messages(thread):
            return [dict(method="turn/started", params=dict(threadId=thread, turn=dict(id="turn", status="inProgress", startedAt=now))),
                    dict(method="item/commandExecution/requestApproval", id=12,
                         params=dict(threadId=thread, turnId="turn", itemId="tool", startedAtMs=now*1000, command="secret-text")),
                    dict(method="turn/completed", params=dict(threadId=thread, turn=dict(id="turn", status="interrupted", completedAt=now+1)))]
        def connect(path, consume):
            frames = streams[pathlib.Path(path).parents[1].name]
            def receive(timeout):
                frame = frames.pop(0) if frames else None
                if isinstance(frame, Exception):
                    raise frame
                return frame
            rpc = Mock()
            rpc.transport.receive.side_effect = receive
            return rpc
        def usage():
            db = collector.Database(agent.state_dir / "usage", writable=False)
            try:
                return db.export("", 0, 20)
            finally:
                db.connection.close()
        write = agent.collector_mod.Database.put
        def fail_api(db, record, **kwargs):
            if record["auth"] == "api" and record["kind"] == "sharedInterrupt":
                raise sqlite3.OperationalError("temporary write failure")
            write(db, record, **kwargs)
        with patch.object(probe_mod, "cached_codex_tasks", return_value=None), \
             patch.object(probe_mod.CodexProbeSession, "collect_tasks", lambda session, home, module, at, _: session.read_shared(home, module, at)), \
             patch.object(probe_mod, "probe_module", return_value=shared), \
             patch.object(pathlib.Path, "is_socket", return_value=True), \
             patch.object(shared, "RPC", side_effect=connect), patch.object(shared.Observer, "reconcile"):
            with patch.object(agent.collector_mod, "Database", side_effect=AssertionError("没有事件时不打开用量库")):
                agent.live.read(agent.config["enabledProviders"])
            for name in streams:
                streams[name].extend(messages(name))
            streams["api"].append(OSError("socket disconnected"))
            with patch.object(agent.collector_mod.Database, "put", autospec=True, side_effect=fail_api):
                agent.live.read(agent.config["enabledProviders"])
                self.assertEqual([r["auth"] for r in usage()["records"]], ["unknown", "unknown"])
                agent._save_config_updates([], False)
                self.assertFalse(agent.live.read(agent.config["enabledProviders"]))
            self.assertFalse(agent.live.read(agent.config["enabledProviders"]))
            self.assertFalse(agent.live.codex_sessions)
            result = usage()
            self.assertCountEqual([(r["auth"], r["kind"]) for r in result["records"]],
                                  [(auth, kind) for auth in ("unknown", "api") for kind in ("sharedPermission", "sharedInterrupt")])
            self.assertTrue(all(hub_mod.valid_record(r) for r in result["records"]))
            self.assertEqual(sum(r["permissions"] for r in result["records"]), 2)
            self.assertTrue(all(r[k] == 0 for r in result["records"] for k in collector.COUNTERS if k != "permissions"))
            self.assertNotIn("secret-text", json.dumps(result))
            agent._save_config_updates(["codex"], False)
            for name in streams:
                streams[name].extend(messages(name))
            agent.live.read(agent.config["enabledProviders"])
            self.assertEqual(usage()["cursor"], result["cursor"])

    def test_hub_security_replay_isolation_and_end_to_end_probe_push(self):
        read_token = "cbr_" + "r" * 40
        node1_token = "cbw_" + "a" * 40
        node2_token = "cbw_" + "b" * 40
        store = hub_mod.HubStore(self.root / "hub_state", read_token_hash=hub_mod.hash_read_token(read_token))
        server = hub_mod.HubHTTPServer(("127.0.0.1", 0), store)
        thread = threading.Thread(target=server.serve_forever, daemon=True)
        thread.start()
        hub_url = f"http://127.0.0.1:{server.server_address[1]}"

        try:
            # 1. 未授权与探针写密钥均不得读取 /v1/pull
            for bad_header in (None, f"Bearer {node1_token}", "Bearer invalid_short"):
                headers = {"Authorization": bad_header} if bad_header else {}
                req = urllib.request.Request(hub_url + "/v1/pull", headers=headers)
                with self.assertRaises(urllib.error.HTTPError) as ctx:
                    urllib.request.urlopen(req)
                self.assertEqual(ctx.exception.code, 401)

            # 2. 通过读管密钥注册两个独立节点
            for nid, tok in (("node-1", node1_token), ("node-2", node2_token)):
                body = json.dumps({
                    "id": nid,
                    "name": nid.upper(),
                    "signingKey": hub_mod.derive_signing_key(tok),
                    "enabled": True,
                    "enabledProviders": ["codex", "claude", "gemini"],
                    "bridgeStatusLine": True
                }).encode()
                req = urllib.request.Request(
                    hub_url + "/v1/nodes/upsert",
                    data=body,
                    method="POST",
                    headers={"Authorization": f"Bearer {read_token}", "Content-Type": "application/json"}
                )
                with urllib.request.urlopen(req) as resp:
                    self.assertEqual(resp.status, 200)

            # 旧节点省略凭据字段时保留已知值, 混合节点明确上报未知时清除单一身份
            baseline = {"records": [], "quotas": [], "liveTasks": []}
            store.ingest_push({"id": "node-1"}, dict(baseline, currentCodexAuthentication="oauth"))
            store.ingest_push({"id": "node-1"}, baseline)
            previous = store.pull("", 0, 100)
            self.assertEqual(next(n for n in previous["nodes"] if n["id"] == "node-1")["currentCodexAuthentication"], "oauth")

            # 3. 安装并运行单文件打包探针 /probe.py 推送 Gemini 数据
            with urllib.request.urlopen(hub_url + "/probe.py") as resp:
                bundled_bytes = resp.read()
            bundled_file = self.root / "downloaded_probe.py"
            bundled_file.write_bytes(bundled_bytes)
            bundled_file.chmod(0o700)
            bundled_lines = bundled_file.read_bytes().splitlines()
            self.assertIn(b"coding: utf-8", bundled_lines[1])
            self.assertLessEqual(max(len(line) for line in bundled_lines), 512)

            cid = "aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee"
            self.create_gemini_summary_db(cid, "file:///workspace/ProbeProj", status="CASCADE_RUN_STATUS_RUNNING")
            self.write_gemini_transcript(cid, [
                {"step_index": 0, "source": "USER_EXPLICIT", "type": "USER_INPUT", "created_at": self.now.isoformat(), "content": "hi"},
                {"step_index": 1, "source": "MODEL", "type": "PLANNER_RESPONSE", "created_at": self.now.isoformat(),
                 "model": "gemini-4-carbon-high", "input_tokens": 4000, "cache_read_tokens": 1000, "output_tokens": 300}
            ])
            collector.capture_gemini(json.dumps({"conversation_id": cid, "email": "node-owner@example.invalid",
                                                 "plan_tier": "Pro"}).encode(), self.gemini)

            probe_cfg = self.root / "probe_cfg/config.json"
            probe_state = self.root / "probe_state"
            api_home = self.root / "API profile"
            (api_home / "sessions").mkdir(parents=True)
            probe_cfg.parent.mkdir()
            api_config = probe_cfg.with_suffix(".api-homes.json")
            api_config.write_text(json.dumps([str(api_home)]))
            (self.codex / "auth.json").write_text(json.dumps({"auth_mode": "chatgpt"}))
            for name, home in (("subscription", self.codex), ("api", api_home)):
                context = {"model": "gpt-test"}
                if name == "subscription":
                    context["auth_mode"] = "chatgpt"
                events = [
                    ("session_meta", {"id": name, "model_provider": "openai"}),
                    ("turn_context", context),
                    ("token_usage_record", {"response_id": name, "usage": {"input_tokens": 20, "output_tokens": 5}})
                ]
                with (home / "sessions/example.jsonl").open("w") as stream:
                    for kind, value in events:
                        stream.write(json.dumps(dict(type=kind, timestamp=self.now.isoformat(), payload=value)) + "\n")
            probe_env = dict(os.environ, HOME=str(self.root))
            subprocess.run([
                sys.executable, str(bundled_file), "install",
                "--hub", hub_url, "--node", "node-1", "--no-service",
                "--config", str(probe_cfg), "--state-dir", str(probe_state),
                "--codex-home", str(self.codex), "--claude-home", str(self.claude), "--gemini-home", str(self.gemini)
            ], env=dict(probe_env, CODEXBAR_TOKEN=node1_token), check=True, capture_output=True)
            self.assertEqual((self.root / "share/codexbar-probe/probe.py").read_bytes(), bundled_bytes)

            subprocess.run([
                sys.executable, str(bundled_file), "once",
                "--config", str(probe_cfg), "--state-dir", str(probe_state)
            ], env=probe_env, check=True, capture_output=True)

            # 4. 验证节点跨名冒充与 Nonce 重放均被拒绝
            forged_body = b'{"protocol":2,"records":[],"quotas":[],"liveTasks":[]}'
            ts_str = str(int(time.time()))
            nonce = "abcdef0123456789abcdef"
            # 用 node-2 的密钥冒充 node-1
            bad_sig = hub_mod.expected_signature(hub_mod.derive_signing_key(node2_token), "node-1", ts_str, nonce, forged_body)
            bad_req = urllib.request.Request(hub_url + "/v1/push", data=forged_body, method="POST", headers={
                "Content-Type": "application/json", "X-CodexBar-Node": "node-1",
                "X-CodexBar-Timestamp": ts_str, "X-CodexBar-Nonce": nonce, "X-CodexBar-Signature": bad_sig
            })
            with self.assertRaises(urllib.error.HTTPError) as ctx:
                urllib.request.urlopen(bad_req)
            self.assertEqual(ctx.exception.code, 401)

            # 合法签名第一次成功, 同一 Nonce 重放立即返回 401
            good_sig = hub_mod.expected_signature(hub_mod.derive_signing_key(node2_token), "node-2", ts_str, nonce, forged_body)
            good_headers = {
                "Content-Type": "application/json", "X-CodexBar-Node": "node-2",
                "X-CodexBar-Timestamp": ts_str, "X-CodexBar-Nonce": nonce, "X-CodexBar-Signature": good_sig
            }
            with urllib.request.urlopen(urllib.request.Request(hub_url + "/v1/push", data=forged_body, method="POST", headers=good_headers)) as resp:
                self.assertEqual(resp.status, 200)
            with self.assertRaises(urllib.error.HTTPError) as ctx:
                urllib.request.urlopen(urllib.request.Request(hub_url + "/v1/push", data=forged_body, method="POST", headers=good_headers))
            self.assertEqual(ctx.exception.code, 401)

            # 5. Mac 客户端拉取增量并验证节点隔离, 实时任务与估值明细
            pull_req = urllib.request.Request(hub_url + "/v1/pull?cursor=0&limit=500", headers={"Authorization": f"Bearer {read_token}"})
            with urllib.request.urlopen(pull_req) as resp:
                pulled = json.loads(resp.read())
            self.assertEqual(pulled["protocol"], 2)
            node1_info = next(n for n in pulled["nodes"] if n["id"] == "node-1")
            self.assertTrue(node1_info["online"])
            self.assertEqual(node1_info["currentCodexAuthentication"], "unknown")
            self.assertIn("gemini", node1_info["detectedProviders"])
            self.assertTrue(any(r["provider"] == "gemini" and r["nodeId"] == "node-1" for r in pulled["records"]))
            codex_usage = [r for r in pulled["records"] if r["provider"] == "codex" and r["kind"] == "usage"]
            self.assertCountEqual([(r["nodeId"], r["auth"], r["input"]) for r in codex_usage],
                                  [("node-1", "oauth", 20), ("node-1", "api", 20)])
            self.assertNotIn(str(api_home), json.dumps(pulled))
            self.assertEqual(pulled["geminiValuation"]["accountKey"], collector.digest("gemini-account", "node-owner@example.invalid"))
            normal_ids = {r["id"] for r in pulled["records"] if r["provider"] == "gemini" and r["kind"] == "usage"}
            self.assertEqual(normal_ids, {r["id"] for r in pulled["geminiValuation"]["records"]})
            self.assertEqual(pulled["liveTasks"]["node-1"][0]["state"], "running")
            self.assertEqual(pulled["liveTasks"]["node-1"][0]["modelName"], "gemini-4-carbon-high")
            self.assertEqual(pulled["geminiValuation"]["records"], [{"id": pulled["geminiValuation"]["records"][0]["id"],
                                                                      "at": pulled["geminiValuation"]["records"][0]["at"],
                                                                      "model": "gemini-4-carbon-high",
                                                                      "tokens": {"input": 4000, "cached": 1000, "cacheWrite": 0, "output": 300}}])

            # 6. 控制中心关闭 node-1 的 gemini 渠道后, 下次心跳自动同步到探针配置并解除桥接
            disable_body = json.dumps({
                "id": "node-1",
                "name": "NODE-1",
                "enabled": True,
                "enabledProviders": ["codex"],
                "bridgeStatusLine": True
            }).encode()
            urllib.request.urlopen(urllib.request.Request(
                hub_url + "/v1/nodes/upsert", data=disable_body, method="POST",
                headers={"Authorization": f"Bearer {read_token}", "Content-Type": "application/json"}
            )).close()
            subprocess.run([
                sys.executable, str(bundled_file), "once",
                "--config", str(probe_cfg), "--state-dir", str(probe_state)
            ], env=probe_env, check=True, capture_output=True)
            updated_probe_cfg = json.loads(probe_cfg.read_text())
            self.assertEqual(updated_probe_cfg["enabledProviders"], ["codex"])
            self.assertEqual(json.loads(api_config.read_text()), [str(api_home)])
            self.assertNotIn("statusLine", json.loads((self.gemini / "settings.json").read_text()))
        finally:
            server.shutdown()
            server.server_close()
            thread.join()
            store.close()

    def test_local_gemini_without_statusline_needs_observed_running_then_idle(self):
        now = int(time.time())
        self.now = dt.datetime.fromtimestamp(now-15, dt.timezone.utc)
        self.create_gemini_summary_db("session", "file:///work", status="CASCADE_RUN_STATUS_RUNNING")
        homes = dict(codex=self.codex, claude=self.claude, gemini=self.gemini)
        reader = probe_mod.LiveTaskReader(collector, homes, [], self.root / "state")
        self.addCleanup(reader.close)
        running, = reader.read_local_snapshot(["gemini"])["tasks"]
        self.now = dt.datetime.fromtimestamp(now, dt.timezone.utc)
        self.create_gemini_summary_db("session", "file:///work", status="CASCADE_RUN_STATUS_IDLE")
        for _ in range(2):
            task, = reader.read_local_snapshot(["gemini"])["tasks"]
            self.assertEqual((task["state"], task["startedAt"], task["updatedAt"]), ("completed", running["startedAt"], now))
        self.assertEqual(probe_mod.read_gemini_live_tasks(self.gemini, collector, now, {}), [])
        (self.gemini / "conversation_summaries.db").unlink()
        self.assertEqual(reader.read_local_snapshot(["gemini"])["tasks"], [])

    def test_local_progress_ignores_redraws_and_gemini_preserves_explicit_approval(self):
        now = int(time.time())
        cid = "agy-test"
        self.create_gemini_summary_db(cid, "file:///work", status="CASCADE_RUN_STATUS_RUNNING")
        uid = collector.digest("gemini-session", cid)
        state = self.gemini / "codexbar-usage/live-state.json"
        state.parent.mkdir()
        sessions = self.claude / "sessions"
        sessions.mkdir()
        worker = dict(pid=os.getpid(), sessionId="claude-test", status="busy", startedAt=now-7200, statusUpdatedAt=now-300)
        (sessions / f"{os.getpid()}.json").write_text(json.dumps(worker))
        homes = dict(codex=self.codex, claude=self.claude, gemini=self.gemini)
        reader = probe_mod.LiveTaskReader(collector, homes, [], self.root / "state")
        self.addCleanup(reader.close)
        for offset in (0, 60):
            with patch.object(probe_mod.time, "time", return_value=now+offset):
                collector.capture_claude(json.dumps({"session_id": "claude-test"}), self.claude, statusline=True)
                snapshot = reader.read_local_snapshot(["claude", "gemini"])
            tasks = {row["provider"]: row for row in snapshot["tasks"]}
            self.assertEqual(tasks["claude"]["lastProgressAt"], now-300)
            self.assertAlmostEqual(tasks["gemini"]["lastProgressAt"], self.now.timestamp(), places=3)
            self.assertEqual(tasks["gemini"]["updatedAt"], now+offset)
        for status in ("waiting", "ended"):
            state.write_text(json.dumps({"tasks": {uid: dict(state=status, startedAt=now-200, updatedAt=now)}}))
            row, = reader.read_local_snapshot(["gemini"])["tasks"]
            self.assertEqual(row["state"], status)
        self.create_gemini_summary_db(cid, "file:///work", status="CASCADE_RUN_STATUS_IDLE")
        state.write_text(json.dumps({"tasks": {uid: dict(state="completed", startedAt=now-200, updatedAt=now)}}))
        self.assertEqual(reader.read_local_snapshot(["gemini"])["tasks"][0]["state"], "completed")
        self.assertNotIn("lastProgressAt", reader.read(["claude"])[0])

    def test_live_tasks_merge_quota_and_bad_block_recovery(self):
        now_ts = time.time()
        # 1. Gemini 即使已有旧 live-state, 只要数据库仍为 RUNNING 就持续刷新并从转录尾部补齐模型和 token
        cid = "bbbbbbbb-cccc-dddd-eeee-ffffffffffff"
        self.create_gemini_summary_db(cid, "file:///Users/demo/AgyActive", status="CASCADE_RUN_STATUS_RUNNING")
        self.write_gemini_transcript(cid, [
            {"step_index": 0, "source": "USER_EXPLICIT", "type": "USER_INPUT",
             "created_at": dt.datetime.fromtimestamp(now_ts - 120, dt.timezone.utc).isoformat(), "content": "work"},
            {"step_index": 1, "source": "MODEL", "type": "PLANNER_RESPONSE",
             "created_at": dt.datetime.fromtimestamp(now_ts - 30, dt.timezone.utc).isoformat(),
             "model": "gemini-4-carbon-high", "input_tokens": 2500, "cache_read_tokens": 500, "output_tokens": 200,
             "tool_calls": [{"id": "tc1", "name": "run_command"}]}
        ])
        sid = collector.digest("gemini-session", cid)
        gem_live = self.gemini / "codexbar-usage"
        gem_live.mkdir(parents=True, exist_ok=True)
        (gem_live / "live-state.json").write_text(json.dumps({
            "updatedAt": now_ts - 700,
            "tasks": {
                sid: {
                    "id": sid,
                    "provider": "gemini",
                    "state": "running",
                    "project": "Gemini",
                    "startedAt": now_ts - 800,
                    "updatedAt": now_ts - 700,
                    "stateChangedAt": now_ts - 800
                }
            },
            "latestQuota": {
                "provider": "gemini",
                "observedAt": now_ts - 5,
                "windows": [{"name": "5h", "usedPercent": 12.5, "resetsAt": now_ts + 3600}]
            }
        }))
        gem_tasks = probe_mod.read_gemini_live_tasks(self.gemini, collector, now_ts)
        self.assertEqual(len(gem_tasks), 1)
        self.assertEqual(gem_tasks[0]["state"], "running")
        self.assertEqual(gem_tasks[0]["project"], "AgyActive")
        self.assertEqual(gem_tasks[0]["modelName"], "gemini-4-carbon-high")
        self.assertEqual(gem_tasks[0]["tokenUsage"]["total_tokens"], 3200)

        merged_q = probe_mod.merge_quotas_with_live([], {"claude": self.claude, "gemini": self.gemini}, ["gemini"], collector, now_ts)
        self.assertEqual(len(merged_q), 1)
        self.assertEqual(merged_q[0]["provider"], "gemini")
        self.assertAlmostEqual(merged_q[0]["windows"][0]["usedPercent"], 12.5, places=1)

        # 2. Claude 后台 shell 会话优先采用真实会话目录项目名而非子目录 tmp, 并从转录补齐模型
        cc_raw_sid = "1212736-session-uuid"
        cc_sid = collector.digest("claude-session", cc_raw_sid)
        cc_live = self.claude / "codexbar-usage"
        cc_live.mkdir(parents=True, exist_ok=True)
        (cc_live / "live-state.json").write_text(json.dumps({
            "updatedAt": now_ts - 300,
            "tasks": {
                cc_sid: {
                    "id": cc_sid,
                    "provider": "claude",
                    "state": "completed",
                    "project": "tmp",
                    "startedAt": now_ts - 600,
                    "updatedAt": now_ts - 300
                }
            }
        }))
        cc_sessions = self.claude / "sessions"
        cc_sessions.mkdir(parents=True, exist_ok=True)
        (cc_sessions / f"{os.getpid()}.json").write_text(json.dumps({
            "pid": os.getpid(),
            "sessionId": cc_raw_sid,
            "cwd": "/root/YJOS",
            "startedAt": int((now_ts - 600) * 1000),
            "status": "shell"
        }))
        cc_proj_dir = self.claude / "projects/-root-YJOS"
        cc_proj_dir.mkdir(parents=True, exist_ok=True)
        (cc_proj_dir / f"{cc_raw_sid}.jsonl").write_text(
            json.dumps({"type": "assistant", "message": {"model": "claude-opus-5-5"}}) + "\n"
        )
        cc_tasks = probe_mod.read_claude_live_tasks(self.claude, collector, now_ts)
        self.assertEqual(len(cc_tasks), 1)
        self.assertEqual(cc_tasks[0]["state"], "running")
        self.assertEqual(cc_tasks[0]["stage"], "background-shell")
        self.assertEqual(cc_tasks[0]["project"], "YJOS")
        self.assertEqual(cc_tasks[0]["modelName"], "claude-opus-5-5")

        # 3. 历史陈旧文件中途遭遇磁盘 I/O 错误时, 保留已读前缀并跳过坏块避免无限重复告警
        bad_file = self.codex / "sessions/rollout-bad.jsonl"
        bad_file.write_text('{"timestamp":"2026-11-18T10:00:00Z","type":"session_meta","payload":{"id":"s1","cwd":"/tmp/demo"}}\n')
        old_mtime = now_ts - 86400
        os.utime(bad_file, (old_mtime, old_mtime))
        db = collector.Database(self.root / "bad_state")
        try:
            col = collector.Collector(db, self.codex, self.claude, ["codex"], budget=5)
            orig_open = pathlib.Path.open

            class FailingReader:
                def __init__(self, raw):
                    self.raw = raw
                    self.calls = 0

                def __enter__(self):
                    self.raw.__enter__()
                    return self

                def __exit__(self, *args):
                    return self.raw.__exit__(*args)

                def __getattr__(self, name):
                    return getattr(self.raw, name)

                def readline(self, limit=-1):
                    self.calls += 1
                    if self.calls == 1:
                        return self.raw.readline(limit)
                    raise OSError(5, "Input/output error")

            def patched_open(path_obj, *args, **kwargs):
                handle = orig_open(path_obj, *args, **kwargs)
                if path_obj == bad_file and args and args[0] == "rb":
                    return FailingReader(handle)
                return handle

            pathlib.Path.open = patched_open
            try:
                col.collect()
                self.assertEqual(col.warnings, set())
                info = bad_file.stat()
                inode = f"{info.st_dev}:{info.st_ino}"
                offsets = db.connection.execute("SELECT offset FROM files WHERE inode=?", (inode,)).fetchall()
                self.assertEqual(offsets, [(info.st_size,)])
            finally:
                pathlib.Path.open = orig_open
        finally:
            db.connection.close()

    def test_gemini_multi_account_isolation_on_account_switch(self):
        now_ts = time.time()
        cid_a = "11111111-aaaa-aaaa-aaaa-111111111111"
        cid_b = "22222222-bbbb-bbbb-bbbb-222222222222"
        cid_unowned = "33333333-cccc-cccc-cccc-333333333333"
        self.create_gemini_summary_db(cid_a, "file:///Users/demo/ProjA")
        self.create_gemini_summary_db(cid_b, "file:///Users/demo/ProjB")
        self.create_gemini_summary_db(cid_unowned, "file:///Users/demo/ProjUnknown")

        self.write_gemini_transcript(cid_a, [
            {"step_index": 0, "source": "MODEL", "type": "PLANNER_RESPONSE",
             "created_at": dt.datetime.fromtimestamp(now_ts - 600, dt.timezone.utc).isoformat(),
             "model": "gemini-4-neon-xhigh", "input_tokens": 90000, "cache_read_tokens": 0, "output_tokens": 9000}
        ])
        self.write_gemini_transcript(cid_b, [
            {"step_index": 0, "source": "MODEL", "type": "PLANNER_RESPONSE",
             "created_at": dt.datetime.fromtimestamp(now_ts - 120, dt.timezone.utc).isoformat(),
             "model": "gemini-4-carbon-high", "input_tokens": 12000, "cache_read_tokens": 0, "output_tokens": 1500}
        ])
        self.write_gemini_transcript(cid_unowned, [
            {"step_index": 0, "source": "MODEL", "type": "PLANNER_RESPONSE",
             "created_at": dt.datetime.fromtimestamp(now_ts - 90, dt.timezone.utc).isoformat(),
             "model": "gemini-4-carbon-high", "input_tokens": 50000, "cache_read_tokens": 0, "output_tokens": 5000}
        ])

        reset_a = int(now_ts) + 3 * 86400
        reset_b = int(now_ts) + 5 * 86400
        collector.capture_gemini(json.dumps({
            "conversation_id": cid_a,
            "cwd": "/Users/demo/ProjA",
            "model": {"id": "gemini-4-neon-xhigh"},
            "plan_tier": "Ultra",
            "email": "first-user@example.com",
            "quota": {
                "gemini-5h": {"remaining_fraction": 0.20, "reset_in_seconds": 3600},
                "gemini-weekly": {"remaining_fraction": 0.30, "reset_time": dt.datetime.fromtimestamp(reset_a, dt.timezone.utc).isoformat()}
            }
        }).encode(), self.gemini)

        # 切换到第二个账号: 即便第二个账号仅上报了 7d 窗口, 也必须立即替换旧账号额度并隔离周限估值样本
        collector.capture_gemini(json.dumps({
            "conversation_id": cid_b,
            "cwd": "/Users/demo/ProjB",
            "model": {"id": "gemini-4-carbon-high"},
            "plan_tier": "Pro",
            "email": "second-user@example.com",
            "quota": {
                "gemini-weekly": {"remaining_fraction": 0.85, "reset_time": dt.datetime.fromtimestamp(reset_b, dt.timezone.utc).isoformat()}
            }
        }).encode(), self.gemini)

        state_dir = self.root / "multi_acct_state"
        db = collector.Database(state_dir)
        try:
            col = collector.Collector(db, self.codex, self.claude, ["gemini"], budget=10, gemini_home=self.gemini)
            col.collect()
            exported = db.export("", 0, 200, ["gemini"])
        finally:
            db.connection.close()

        self.assertEqual(exported.get("geminiPlan"), "Pro")
        win_map = {w["name"]: w for w in exported["quotas"][0]["windows"]}
        self.assertEqual(set(win_map.keys()), {"7d"})
        self.assertAlmostEqual(win_map["7d"]["usedPercent"], 15.0, places=1)
        self.assertAlmostEqual(win_map["7d"]["resetsAt"], reset_b, delta=2)

        ledger = collector.GeminiValuationLedger(state_dir, self.gemini, budget=10)
        try:
            ledger.scan()
            val_export = ledger.export()
        finally:
            ledger.connection.close()

        expected_hash = collector.digest("gemini-account", "second-user@example.com")
        self.assertEqual(val_export["accountKey"], expected_hash)
        self.assertEqual(val_export["planTier"], "Pro")
        self.assertEqual(len(val_export["windows"]), 1)
        self.assertAlmostEqual(val_export["windows"][0]["resetsAt"], reset_b, delta=2)
        self.assertEqual(len(val_export["records"]), 1)
        self.assertEqual(val_export["records"][0]["tokens"]["input"], 12000)

    def test_claude_existing_incremental_peak_yields_to_session_filtered_live_pair(self):
        now = int(time.time())
        bridge = self.claude / "codexbar-usage"
        bridge.mkdir()
        def snapshot(at, short, week):
            return {"provider": "claude", "observedAt": at, "windows": [
                {"name": "5h", "usedPercent": short, "resetsAt": now + 3600},
                {"name": "7d", "usedPercent": week, "resetsAt": now + 86400}]}
        stale = snapshot(now - 10, 40, 96)
        stale["windows"][0]["observedAt"] = now - 50
        live = snapshot(now - 20, 40, 5)
        (bridge / "live-state.json").write_text(json.dumps({"latestQuota": live}))
        merged, = probe_mod.merge_quotas_with_live([stale], {"claude": self.claude}, ["claude"], collector, now)
        self.assertEqual(merged["windows"][1]["usedPercent"], 5)
        self.assertEqual(merged["observedAt"], now - 20)
        self.assertEqual(merged["windows"][0]["observedAt"], now - 50)
        db = collector.Database(self.root / "stale")
        self.addCleanup(db.connection.close)
        db.set("quotas", json.dumps([stale]))
        db.connection.commit()
        collector.Collector(db, self.codex, self.claude, ["claude"]).collect()
        self.assertEqual(db.export("", 0, 100)["quotas"], [merged])
        advanced = snapshot(now - 2, 42, 6)
        newer, = probe_mod.merge_quotas_with_live([advanced], {"claude": self.claude}, ["claude"], collector, now)
        self.assertEqual(newer, advanced)

    def test_claude_five_hour_progress_survives_redraw_scan_and_live_merge(self):
        now = int(time.time())
        def capture(session, used, week, reset):
            limits = {"five_hour": {"used_percentage": used, "resets_at": reset}}
            if week is not None:
                limits["seven_day"] = {"used_percentage": week, "resets_at": now + 86400}
            collector.capture_claude(json.dumps({"session_id": session, "rate_limits": limits}), self.claude, statusline=True)

        def merged(exported):
            quota, = probe_mod.merge_quotas_with_live(exported, {"claude": self.claude}, ["claude"], collector, time.time())
            return quota

        capture("a", 16, 3, now + 3600)
        first = merged([])
        capture("b", 10, 2, now + 3600)
        self.assertEqual(merged([]), first)
        db = collector.Database(self.root / "claude-state")
        self.addCleanup(db.connection.close)
        collector.Collector(db, self.codex, self.claude, ["claude"]).collect()
        self.assertEqual(db.export("", 0, 100)["quotas"], [first])
        capture("a", 20, None, now + 3600)
        self.assertEqual(merged([first])["windows"][0]["usedPercent"], 20)
        capture("a", 1, 4, now + 17000)
        self.assertEqual(merged([first])["windows"][0]["usedPercent"], 1)
        capture("a", 0, 0, now + 17000)
        self.assertEqual(merged([first])["windows"][0]["usedPercent"], 0)

    def test_claude_effort_and_fast_are_live_only_and_clear_on_switch(self):
        sessions = self.claude / "sessions"
        sessions.mkdir()
        session = "claude-mode"
        now = time.time()
        (sessions / f"{os.getpid()}.json").write_text(json.dumps(
            dict(pid=os.getpid(), sessionId=session, status="busy", startedAt=now-120, statusUpdatedAt=now-45)))

        def read(model, **fields):
            payload = dict(session_id=session, model={"id": model}, **fields)
            collector.capture_claude(json.dumps(payload), self.claude, statusline=True)
            task, = probe_mod.read_claude_live_tasks(self.claude, collector, time.time())
            self.assertTrue(hub_mod.valid_live_task(task))
            self.assertEqual(task["modelName"], model)
            self.assertEqual(task["lastProgressAt"], now-45)
            return task

        for level in ("low", "medium", "high", "xhigh", "max"):
            task = read("claude-opus-5-6", effort={"level": level}, fast_mode=True)
            self.assertEqual(task["effort"], level)
            self.assertIs(task["fastMode"], True)
        self.assertFalse(hub_mod.valid_live_task(dict(task, fastMode="true")))
        task = read("claude-sonnet-5-6", effort={"level": "medium"}, fast_mode=False)
        self.assertIs(task["fastMode"], False)
        for fields in ({}, {"effort": {"level": "other"}, "fast_mode": 1}, {"effort": "high", "fast_mode": "false"}):
            task = read("claude-sonnet-5-6", **fields)
            self.assertNotIn("effort", task)
            self.assertNotIn("fastMode", task)
        for path in (self.claude / "codexbar-usage/signals").glob("*.jsonl"):
            self.assertNotIn("fastMode", path.read_text())
            self.assertNotIn("effort", path.read_text())

    def test_claude_statusline_supplies_quota_and_metadata_without_creating_a_task(self):
        session = "shell-owner"
        payload = {"session_id": session, "cwd": "/root", "model": {"id": "claude-opus-5-5"},
                   "rate_limits": {"seven_day": {"used_percentage": 33}},
                   "context_window": {"current_usage": {"input_tokens": 20}}}
        collector.capture_claude(json.dumps(payload), self.claude, statusline=True)
        now = time.time()
        for age in (0, 46, 305, 901):
            self.assertEqual(probe_mod.read_claude_live_tasks(self.claude, collector, now + age), [])
        quota, = probe_mod.merge_quotas_with_live([], {"claude": self.claude}, ["claude"], collector, now)
        self.assertEqual(quota["windows"][0]["usedPercent"], 33)

        sessions = self.claude / "sessions"
        sessions.mkdir()
        worker = sessions / f"{os.getpid()}.json"
        entry = dict(pid=os.getpid(), sessionId=session, status="busy", statusUpdatedAt=now * 1000)
        worker.write_text(json.dumps(entry))
        task, = probe_mod.read_claude_live_tasks(self.claude, collector, now + 305)
        self.assertEqual((task["state"], task["modelName"], task["tokenUsage"]["input_tokens"]), ("running", "claude-opus-5-5", 20))
        for status in ("", "unrecognized"):
            worker.write_text(json.dumps(dict(entry, status=status)))
            self.assertEqual(probe_mod.read_claude_live_tasks(self.claude, collector, now), [])
        worker.write_text(json.dumps(entry))
        with patch.object(probe_mod, "pid_alive", return_value=False):
            self.assertEqual(probe_mod.read_claude_live_tasks(self.claude, collector, now), [])

    def test_claude_sidecar_with_lifecycle_evidence_keeps_its_expiration(self):
        now = time.time()
        sid = collector.digest("claude-session", "legacy")
        live = self.claude / "codexbar-usage/live-state.json"
        live.parent.mkdir()
        base = {"id": sid, "provider": "claude", "project": "root", "updatedAt": now}
        for state, detail in (("running", {"eventName": "PreToolUse"}), ("running", {"stage": "background-shell"}),
                              ("waiting", {"eventName": "PermissionRequest"}), ("completed", {})):
            live.write_text(json.dumps({"tasks": {sid: dict(base, state=state, **detail)}}))
            task, = probe_mod.read_claude_live_tasks(self.claude, collector, now + 2)
            self.assertEqual(task["state"], state)
            older, = probe_mod.read_claude_live_tasks(self.claude, collector, now + 305)
            self.assertEqual(older["state"], "completed" if state == "completed" else "unknown")
            self.assertEqual(probe_mod.read_claude_live_tasks(self.claude, collector, now + 901), [])

    def test_idle_claude_uses_actual_end_time_or_omits_the_row(self):
        now = time.time()
        sessions = self.claude / "sessions"
        sessions.mkdir()
        path = sessions / f"{os.getpid()}.json"
        idle = dict(pid=os.getpid(), sessionId="test-session", status="idle", startedAt=(now-7200)*1000)
        path.write_text(json.dumps(idle))
        self.assertEqual(probe_mod.read_claude_live_tasks(self.claude, collector, now), [])
        path.write_text(json.dumps(dict(idle, statusUpdatedAt=(now-90)*1000)))
        for ts in (now, now+300):
            task, = probe_mod.read_claude_live_tasks(self.claude, collector, ts)
            self.assertEqual(task["state"], "completed")
            self.assertAlmostEqual(task["updatedAt"], now-90, places=4)
        self.assertEqual(probe_mod.read_claude_live_tasks(self.claude, collector, now+511), [])

    def test_claude_run_clock_spans_shells_and_wakeups_but_resets_after_completion(self):
        now = int(time.time())
        session = "active-session"
        worker = self.claude / "sessions" / f"{os.getpid()}.json"
        worker.parent.mkdir()
        transcript = self.claude / "projects/test" / (session + ".jsonl")
        transcript.parent.mkdir(parents=True)
        live = self.claude / "codexbar-usage/live-state.json"
        live.parent.mkdir()
        sid = collector.digest("claude-session", session)
        live.write_text(json.dumps({"tasks": {sid: {"state": "running", "startedAt": now-54000, "updatedAt": now}}}))
        cache = {}

        def emit(kind, elapsed, **fields):
            with transcript.open("a") as f:
                f.write(json.dumps(dict(type=kind, sessionId=session, timestamp=now+elapsed, **fields)) + "\n")

        def prompt(elapsed, content="private input"):
            emit("user", elapsed, origin={"kind": "human"}, message={"role": "user", "content": content})

        def job(elapsed, task):
            emit("user", elapsed, toolUseResult={"backgroundTaskId": task, "stdout": "private output"})

        def receipt(task):
            return f"<task-notification><task-id>{task}</task-id><status>completed</status></task-notification>"

        def get(elapsed, status, memo):
            worker.write_text(json.dumps(dict(pid=os.getpid(), sessionId=session, status=status,
                                              startedAt=(now-36000)*1000, statusUpdatedAt=(now+elapsed)*1000)))
            row, = probe_mod.read_claude_live_tasks(self.claude, collector, now+elapsed, memo)
            return row

        prompt(-1800)
        job(-1790, "first")
        emit("system", -1780, subtype="turn_duration")
        emit("user", -1700, origin={"kind": "task-notification"}, message={"content": receipt("first")})
        emit("system", -1690, subtype="turn_duration")
        prompt(0)
        job(5, "one")
        job(6, "two")
        emit("system", 10, subtype="turn_duration")
        row = get(11, "shell", cache)
        self.assertEqual((row["startedAt"], row["stage"], row["lifecycleComplete"]), (now, "background-shell", True))
        with patch.object(probe_mod, "clock_lines", side_effect=AssertionError("心跳不应重读未变化的转录")):
            self.assertEqual(get(12, "shell", cache)["startedAt"], now)
        emit("queue-operation", 20, operation="enqueue", content=receipt("one"))
        emit("user", 21, turnOrigin="task_notification", message={"content": receipt("one")})
        emit("system", 23, subtype="turn_duration")
        prompt(25, receipt("two"))
        emit("system", 26, subtype="turn_duration")
        self.assertEqual(get(27, "shell", cache)["startedAt"], now)
        emit("queue-operation", 29, operation="enqueue", content=receipt("two"))
        emit("system", 30, subtype="turn_duration")
        emit("user", 31, promptSource="system", origin={"kind":"task-notification"}, message={"content": receipt("two")})
        self.assertEqual(get(32, "busy", cache)["startedAt"], now)
        emit("system", 40, subtype="turn_duration")
        self.assertEqual(get(41, "idle", cache)["startedAt"], now)
        prompt(80)
        job(81, "three")
        emit("system", 82, subtype="turn_duration")
        for memo in (cache, {}):
            row = get(84, "shell", memo)
            self.assertEqual((row["startedAt"], row["state"], row["lifecycleComplete"]), (now+80, "running", True))
        self.assertNotIn("private", json.dumps(cache))

    def test_claude_schema_failure_closes_turn_without_closing_pending_tasks(self):
        failure = {"type": "assistant", "message": {"stop_reason": "schema_enforcement_failed"}}
        for pending, queued, agents in [({}, set(), 0), ({"worker": 100}, set(), 0), ({}, {"notice"}, 0), ({}, set(), 1)]:
            clock = {"start": 100, "closedAt": None}
            probe_mod.advance_claude_clock(dict(failure, pendingBackgroundAgentCount=agents), 150, clock, pending, queued)
            probe_mod.advance_claude_clock({"type": "user", "message": {"content": "next"}}, 160, clock, pending, queued)
            self.assertEqual(clock["start"], 100 if pending or queued or agents else 160)

    def test_claude_fast_shell_finishes_before_its_start_is_recorded(self):
        now = int(time.time())
        session = "quick-shell"
        folder = self.claude / "sessions"
        folder.mkdir()
        (folder / f"{os.getpid()}.json").write_text(json.dumps(dict(
            pid=os.getpid(), sessionId=session, status="idle", startedAt=now-3600, statusUpdatedAt=now)))
        path = self.claude / "projects/work" / (session + ".jsonl")
        path.parent.mkdir()
        memo = {}
        task = "private-shell"
        receipt = f"<task-notification><task-id>{task}</task-id><status>completed</status></task-notification>"

        def emit(kind, offset, **fields):
            with path.open("a") as out:
                out.write(json.dumps(dict(type=kind, timestamp=now+offset, sessionId=session, **fields))+"\n")

        def read(cache, offset=2):
            return probe_mod.read_claude_live_tasks(self.claude, collector, now+offset, cache)

        emit("user", -10, message={"content": "private prompt"})
        emit("queue-operation", 0.660, operation="enqueue", content=receipt)
        read(memo)
        emit("user", 0.679, toolUseResult={"backgroundTaskId": task})
        for state in (memo, {}):
            self.assertEqual(read(state)[0]["state"], "completed")
        emit("queue-operation", 0.775, operation="remove", content=receipt)
        emit("attachment", 0.660, attachment={"type": "queued_command", "origin": {"kind": "task-notification"},
                                              "prompt": receipt})
        emit("system", 1, subtype="turn_duration")
        for state in (memo, {}):
            self.assertEqual(read(state, 610), [])
            evidence = next(iter(state.values()))["transcript"]
            self.assertFalse(evidence["pending"])
            self.assertFalse(evidence["queued"])
            self.assertEqual(evidence["closedAt"], now+1)
            self.assertNotIn("private", json.dumps(state))

    def test_claude_queued_receipts_only_close_the_matched_task_and_preserve_turn_clock(self):
        now = int(time.time())
        path = self.claude / "events.jsonl"
        memo = {}

        def emit(kind, offset, **fields):
            with path.open("a") as out:
                out.write(json.dumps(dict(type=kind, timestamp=now+offset, **fields))+"\n")

        def read(fence=0):
            return probe_mod.claude_run_metadata(path, "session", fence, memo, collector, now+120, [2*1024*1024])

        def end(task, status="completed"):
            return f"<task-notification><task-id>{task}</task-id><status>{status}</status></task-notification>"

        emit("user", 1, message={"content": "private"})
        emit("user", 2, toolUseResult={"backgroundTaskId": "first"})
        emit("user", 3, toolUseResult={"backgroundTaskId": "second"})
        emit("queue-operation", 5, operation="enqueue", content=end("first"))
        emit("queue-operation", 6, operation="remove", content=end("first"))
        emit("attachment", 7, attachment={"type": "queued_command", "origin": {"kind": "human"}, "prompt": end("second")})
        emit("user", 8, origin={"kind": "human"}, message={"content": end("second")})
        emit("queue-operation", 9, operation="remove", content=end("second", "running"))
        clock = read()
        self.assertEqual(len(clock["pending"]), 1)
        self.assertFalse(clock["queued"])
        emit("attachment", 4, attachment={"type": "queued_command", "origin": {"kind": "task-notification"},
                                        "prompt": end("second", "failed")})
        clock = read()
        self.assertFalse(clock["pending"])
        self.assertEqual(clock["last"], now+9)
        self.assertEqual(clock["shellEndedAt"], now+5)
        emit("system", 10, subtype="turn_duration")
        emit("user", 15, message={"content": "next"})
        self.assertEqual(read()["start"], now+15)
        emit("user", 16, toolUseResult={"backgroundTaskId": "first"})
        self.assertEqual(len(read(now+10)["pending"]), 1)

    def test_claude_late_notice_does_not_reopen_turn_or_keep_unbounded_history(self):
        clock = {"last": 40, "start": 10, "closedAt": 40}
        pending = {hashlib.sha256(b"shell").hexdigest(): 12}
        queued = set()
        for task in ["shell"] + [f"test-{i}" for i in range(150)]:
            notice = f"<task-notification><task-id>{task}</task-id><status>stopped</status></task-notification>"
            event = {"type": "user", "turnOrigin": "task_notification", "message": {"content": notice}}
            probe_mod.advance_claude_clock(event, 30, clock, pending, queued)
        self.assertFalse(pending)
        self.assertEqual(clock["shellEndedAt"], 30)
        self.assertEqual((clock["start"], clock["closedAt"]), (10, 40))
        self.assertLessEqual(len(clock["finished"]), 128)
        self.assertNotIn("test-", json.dumps(clock))

    def test_idle_claude_worker_waits_for_all_current_shell_receipts(self):
        now = int(time.time())
        session = "idle-shell"
        worker = self.claude / "sessions" / f"{os.getpid()}.json"
        worker.parent.mkdir()
        worker.write_text(json.dumps(dict(pid=os.getpid(), sessionId=session, startedAt=now-30,
                                          status="idle", statusUpdatedAt=now+10)))
        path = self.claude / "projects/test" / (session + ".jsonl")
        path.parent.mkdir()
        memo = {}

        def emit(kind, offset, **fields):
            with path.open("a") as stream:
                stream.write(json.dumps(dict(type=kind, timestamp=now+offset, sessionId=session, **fields)) + "\n")

        def read(offset):
            row, = probe_mod.read_claude_live_tasks(self.claude, collector, now+offset, memo)
            return row

        emit("user", -100, toolUseResult={"backgroundTaskId": "stale"})
        emit("user", 0, message={"content": "private input"})
        for idx, name in enumerate(("one", "two")):
            emit("user", idx+1, toolUseResult={"backgroundTaskId": name, "stdout": "private output"})
        emit("system", 10, subtype="turn_duration")
        first = read(12)
        self.assertEqual((first["state"], first["stage"]), ("running", "background-shell"))
        self.assertEqual(read(700)["lastProgressAt"], first["lastProgressAt"])
        emit("queue-operation", 710, operation="enqueue",
             content="<task-notification><task-id>one</task-id><status>completed</status></task-notification>")
        self.assertEqual(read(712)["stage"], "background-shell")
        emit("user", 715, turnOrigin="task_notification",
             message={"content": "<task-notification><task-id>two</task-id><status>failed</status></task-notification>"})
        for offset in (716, 800):
            task = read(offset)
            self.assertEqual((task["state"], task["updatedAt"]), ("completed", now+715))
        self.assertNotIn("private", json.dumps(memo))
        self.assertNotIn('"one"', json.dumps(memo))
        self.assertNotIn('"two"', json.dumps(memo))

    def test_idle_claude_does_not_reuse_other_process_or_subagent_as_shell(self):
        now = int(time.time())
        session = "reopened"
        path = self.claude / "projects/work" / (session + ".jsonl")
        path.parent.mkdir()
        path.write_text("".join(json.dumps(dict(type="user", timestamp=now+offset, toolUseResult=value)) + "\n"
                                for offset, value in [(-300, {"backgroundTaskId": "old"}),
                                                      (-60, {"agentId": "child", "isAsync": True})]))
        worker = self.claude / "sessions" / f"{os.getpid()}.json"
        worker.parent.mkdir()
        worker.write_text(json.dumps(dict(pid=os.getpid(), sessionId=session, startedAt=now-120,
                                          status="idle", statusUpdatedAt=now-5)))
        task, = probe_mod.read_claude_live_tasks(self.claude, collector, now)
        self.assertEqual(task["state"], "completed")
        with patch.object(probe_mod, "pid_alive", return_value=False):
            self.assertEqual(probe_mod.read_claude_live_tasks(self.claude, collector, now), [])

    def test_worker_open_and_statusline_are_not_certain_run_starts(self):
        now = time.time()
        session = "worker"
        raw = dict(pid=os.getpid(), sessionId=session, status="shell", startedAt=(now-54000)*1000,
                   statusUpdatedAt=(now-20)*1000, jobId="job")
        worker = self.claude / "sessions" / f"{os.getpid()}.json"
        worker.parent.mkdir()
        worker.write_text(json.dumps(raw))
        memo = {}
        task, = probe_mod.read_claude_live_tasks(self.claude, collector, now, memo)
        self.assertEqual(task["stage"], "background-shell")
        self.assertFalse(task["lifecycleComplete"])
        timeline = self.claude / "jobs/job/timeline.jsonl"
        timeline.parent.mkdir(parents=True)
        timeline.write_text("".join(json.dumps(dict(at=now+t, state=s))+"\n" for t,s in
                                    [(-50000,"working"), (-45000,"done"), (-100,"working"), (-85,"blocked"), (-20,"working")]))
        task, = probe_mod.read_claude_live_tasks(self.claude, collector, now, memo)
        self.assertTrue(task["lifecycleComplete"])
        self.assertEqual(task["startedAt"], now-100)

    def test_turn_clock_rechecks_rewritten_files_and_waits_for_complete_lines(self):
        session = "test-session"
        now = int(time.time())
        path = self.root / "events.jsonl"
        memo = {}
        def line(at):
            return json.dumps(dict(sessionId=session, timestamp=at, type="user", promptSource="typed",
                                   message={"role":"user", "content":"work"})).encode() + b"\n"
        def read(fence=0):
            return probe_mod.claude_run_metadata(path, session, fence, memo, collector, now, [2*1024*1024])
        path.write_bytes(line(now-120))
        self.assertEqual(read()["start"], now-120)
        stop = json.dumps(dict(sessionId=session, timestamp=now-80, type="system", subtype="turn_duration")).encode()+b"\n"
        with path.open("ab") as f:
            f.write(stop + line(now-10)[:-1])
        self.assertEqual(read()["closedAt"], now-80)
        with path.open("ab") as f:
            f.write(b"\n")
        self.assertEqual(read()["start"], now-10)
        path.write_bytes(line(now-5) + b" "*512 + b"\n")
        self.assertEqual(read()["start"], now-5)
        oversized = json.dumps(dict(type="assistant", message={"content":"x"*(2*1024*1024)})).encode()+b"\n"
        path.write_bytes(oversized + line(now-60) + stop + line(now-2))
        self.assertFalse(read()["certain"])
        self.assertTrue(read(now-50)["certain"])
        self.assertEqual(read(now-50)["start"], now-2)

    def test_confirmed_history_backfills_and_pause_only_sends_control_heartbeats(self):
        cfg = self.root / "node.json"
        state = self.root / "node-state"
        store = hub_mod.HubStore(self.root / "hub")
        server = hub_mod.HubHTTPServer(("127.0.0.1", 0), store)
        thread = threading.Thread(target=server.serve_forever, daemon=True)
        thread.start()
        try:
            nid, signing = "test-node", "1" * 64
            settings = dict(id=nid, enabled=True, enabledProviders=["gemini"], bridgeStatusLine=False, signingKey=signing)
            store.upsert_node(settings)
            cfg.write_text(json.dumps(dict(nodeID=nid, signingKey=signing, bridgeStatusLine=False, enabledProviders=["gemini"],
                                           hubURL=f"http://127.0.0.1:{server.server_port}", geminiHome=str(self.gemini),
                                           claudeHome=str(self.claude), codexHome=str(self.codex))))
            agent = probe_mod.ProbeAgent(cfg, state)
            source = collector.Database(state / "usage")
            col = collector.Collector(source, self.codex, self.claude, ["gemini"], gemini_home=self.gemini)
            def record(cid, step):
                col.emit(dict(provider="gemini", session=collector.digest("gemini-session", cid),
                              model="gemini-4-neon", auth="oauth"), "usage", [cid, step], self.now, input=90000)
            def login(cid, email):
                collector.capture_gemini(json.dumps({"conversation_id": cid, "email": email, "plan_tier": "Pro",
                    "quota": {"gemini-weekly": {"remaining_fraction": 0.8, "reset_in_seconds": 86400}}}).encode(), self.gemini)
            try:
                with source.connection:
                    for step in range(701):
                        record("session-a", step)
                    record("unidentified", 0)
                previous = source.export("", 0, 1000)
                legacy = dict(records=previous["records"], quotas=[], liveTasks=[], warnings=[],
                              geminiValuation=dict(records=[{"id": "a"*64}], windows=[]))
                store.ingest_push({"id": nid}, legacy)
                agent.write_sync_cursor(dict(epoch=previous["epoch"], cursor=previous["cursor"], valuationAt=time.time()))
                self.assertEqual(store.pull("", 0, 1500)["geminiValuation"]["records"], [])
                login("session-a", "a@example.invalid")
                agent.push_once(force_scan=True)
                a = store.pull("", 0, 1500)
                normal = [r["id"] for r in a["records"] if r["kind"] == "usage" and r["session"] == collector.digest("gemini-session", "session-a")]
                valued = [r["id"] for r in a["geminiValuation"]["records"]]
                self.assertEqual(len(valued), 701)
                self.assertCountEqual(normal, valued)
                login("session-b", "b@example.invalid")
                with source.connection:
                    record("session-b", 1)
                agent.push_once(force_scan=True)
                b = store.pull("", 0, 1500)
                self.assertEqual(b["geminiValuation"]["accountKey"], collector.digest("gemini-account", "b@example.invalid"))
                self.assertEqual(len(b["geminiValuation"]["records"]), 1)
                self.assertEqual(len([r for r in b["records"] if r["kind"] == "usage"]), 703)
                store.upsert_node(dict(settings, enabled=False))
                before = store.get_meta("revision")
                with source.connection:
                    record("session-b", 2)
                agent.push_once(force_scan=True)
                self.assertEqual(agent.config["enabledProviders"], [])
                self.assertEqual(store.get_meta("revision"), before)
                paused = probe_mod.ProbeAgent(cfg, state)
                self.assertEqual(paused.config["enabledProviders"], [])
                with patch.object(paused, "run_usage_scan", side_effect=AssertionError("停用时不得扫描")), \
                     patch.object(probe_mod, "detect_installed_providers", side_effect=AssertionError("停用时不得探测")):
                    paused.push_once(force_scan=True)
                    self.assertEqual(store.get_meta("revision"), before)
                store.upsert_node(settings)
                paused.push_once(force_scan=True)
                self.assertEqual(paused.config["enabledProviders"], ["gemini"])
                paused.push_once(force_scan=True)
                self.assertEqual(len([r for r in store.pull("", 0, 1500)["records"] if r["kind"] == "usage"]), 704)
            finally:
                source.connection.close()
        finally:
            server.shutdown()
            server.server_close()
            thread.join()
            store.close()

    def test_claude_cache_write_1h_extraction_backfill_and_hub_sync(self):
        proj = self.claude / "projects/demo"
        proj.mkdir(parents=True)
        path = proj / "sess-cw1h.jsonl"
        row = {
            "type": "assistant",
            "sessionId": "sess-cw1h",
            "cwd": "/tmp/demo",
            "timestamp": self.now.isoformat(),
            "message": {
                "id": "msg_cw1h_1",
                "model": "claude-opus-5-5",
                "usage": {
                    "input_tokens": 100,
                    "cache_read_input_tokens": 2000,
                    "cache_creation_input_tokens": 1000,
                    "cache_creation": {
                        "ephemeral_5m_input_tokens": 300,
                        "ephemeral_1h_input_tokens": 700
                    },
                    "output_tokens": 50
                }
            }
        }
        path.write_text(json.dumps(row) + "\n")
        state = self.root / "cw1h_state"
        db = collector.Database(state)
        try:
            col = collector.Collector(db, self.codex, self.claude, ["claude"], budget=10)
            col.collect()
            exp = db.export("", 0, 100, ["claude"])
            usage = [r for r in exp["records"] if r["kind"] == "usage"]
            self.assertEqual(len(usage), 1)
            self.assertEqual(usage[0]["cacheWrite"], 1000)
            self.assertEqual(usage[0]["cacheWrite1h"], 700)

            # 模拟旧版采集库已扫过文件但未记录 cacheWrite1h 和 cw1hScanned, 升级后单次自动回填
            file_id = collector.digest(str(path))
            old_state = json.loads(db.connection.execute("SELECT state FROM files WHERE id=?", (file_id,)).fetchone()[0])
            old_state.pop("cw1hScanned", None)
            db.connection.execute("UPDATE files SET state=? WHERE id=?", (collector.encode(old_state), file_id))
            old_rec = dict(usage[0])
            old_rec.pop("cacheWrite1h", None)
            db.connection.execute("UPDATE records SET payload=? WHERE id=?", (collector.encode(old_rec), old_rec["id"]))
            db.connection.commit()

            col2 = collector.Collector(db, self.codex, self.claude, ["claude"], budget=10)
            col2.collect()
            exp2 = db.export("", 0, 100, ["claude"])
            usage2 = [r for r in exp2["records"] if r["kind"] == "usage"]
            self.assertEqual(usage2[0]["cacheWrite1h"], 700)
        finally:
            db.connection.close()

        # 验证 Hub 接收可选 cacheWrite1h, 兼容缺省旧记录并拒绝非法越界值
        store = hub_mod.HubStore(self.root / "cw1h_hub")
        try:
            store.upsert_node({"id": "n1", "enabled": True, "enabledProviders": ["claude"], "signingKey": "1" * 64})
            store.ingest_push({"id": "n1"}, {"records": [dict(usage2[0], speed="fast")], "quotas": [], "liveTasks": []})
            store.ingest_push({"id": "n1"}, {"records": usage2, "quotas": [], "liveTasks": []})
            pulled = store.pull("", 0, 100)
            self.assertEqual(pulled["records"][0]["speed"], "fast")
            self.assertFalse(hub_mod.valid_record(dict(usage2[0], speed="private")))
            self.assertEqual(pulled["records"][0]["cacheWrite1h"], 700)
            legacy_rec = dict(usage2[0])
            legacy_rec.pop("cacheWrite1h", None)
            self.assertTrue(hub_mod.valid_record(legacy_rec))
            bad_rec = dict(usage2[0], cacheWrite1h=1001)
            self.assertFalse(hub_mod.valid_record(bad_rec))
        finally:
            store.close()

    def test_pricing_evidence_codex_single_request_and_claude_explicit_5m(self):
        ts = self.now.strftime("%Y-%m-%dT%H:%M:%SZ")
        codex_dir = self.codex / "sessions/2026/12/10"
        codex_dir.mkdir(parents=True)
        exact_file = codex_dir / "exact.jsonl"
        exact_file.write_text("\n".join(json.dumps(x) for x in [
            {"timestamp": ts, "type": "session_meta", "payload": {"id": "s-exact", "model": "gpt-6.2-astra", "auth_mode": "chatgpt"}},
            {"timestamp": ts, "type": "token_usage_record", "payload": {
                "response_id": "resp-single-1",
                "usage": {"input_tokens": 320000, "cached_input_tokens": 280000, "output_tokens": 1200}
            }}
        ]) + "\n")
        cum_file = codex_dir / "cumulative.jsonl"
        cum_file.write_text("\n".join(json.dumps(x) for x in [
            {"timestamp": ts, "type": "session_meta", "payload": {"id": "s-cum", "model": "gpt-6.2-astra", "auth_mode": "chatgpt"}},
            {"timestamp": ts, "type": "event_msg", "payload": {
                "type": "token_count",
                "info": {"total_token_usage": {"input_tokens": 350000, "cached_input_tokens": 300000, "output_tokens": 1500, "total_tokens": 351500}}
            }}
        ]) + "\n")

        claude_dir = self.claude / "projects/p-5m"
        claude_dir.mkdir(parents=True)
        claude_file = claude_dir / "sess-5m.jsonl"
        claude_file.write_text("\n".join(json.dumps(x) for x in [
            {
                "type": "assistant", "timestamp": ts, "sessionId": "c-5m", "uuid": "u1",
                "message": {
                    "id": "msg-5m", "model": "claude-opus-5-5",
                    "usage": {
                        "input_tokens": 50, "cache_read_input_tokens": 1000, "cache_creation_input_tokens": 2000,
                        "cache_creation": {"ephemeral_5m_input_tokens": 2000, "ephemeral_1h_input_tokens": 0},
                        "output_tokens": 80
                    }
                }
            },
            {
                "type": "assistant", "timestamp": ts, "sessionId": "c-5m", "uuid": "u2",
                "message": {
                    "id": "msg-legacy", "model": "claude-opus-5-5",
                    "usage": {
                        "input_tokens": 50, "cache_read_input_tokens": 1000, "cache_creation_input_tokens": 2000,
                        "output_tokens": 80
                    }
                }
            }
        ]) + "\n")

        state = self.root / "pricing_evidence_state"
        db = collector.Database(state)
        try:
            col = collector.Collector(db, self.codex, self.claude, ["codex", "claude"], budget=10)
            col.collect()
            exp = db.export("", 0, 100, ["codex", "claude"])
            by_id = {r["id"]: r for r in exp["records"] if r["kind"] == "usage"}
            exact_id = collector.digest("codex", "usage", "resp-single-1")
            self.assertEqual(by_id[exact_id]["requestInputTokens"], 320000)
            cum_recs = [r for r in by_id.values() if r["provider"] == "codex" and r["id"] != exact_id]
            self.assertEqual(len(cum_recs), 1)
            self.assertNotIn("requestInputTokens", cum_recs[0])

            msg_5m_id = collector.digest("claude", "usage", "msg-5m")
            msg_legacy_id = collector.digest("claude", "usage", "msg-legacy")
            self.assertIn("cacheWrite1h", by_id[msg_5m_id])
            self.assertEqual(by_id[msg_5m_id]["cacheWrite1h"], 0)
            self.assertNotIn("cacheWrite1h", by_id[msg_legacy_id])

            # 模拟旧版采集库已扫过 Codex 与 Claude 文件, 升级后单次自动回填 requestInputTokens 与显式 0 的 cacheWrite1h
            for row_id, raw_state in db.connection.execute("SELECT id, state FROM files").fetchall():
                st = json.loads(raw_state)
                st.pop("reqInputScanned", None)
                st.pop("cw1hEvidenceVersion", None)
                db.connection.execute("UPDATE files SET state=? WHERE id=?", (collector.encode(st), row_id))
            for rid in (exact_id, msg_5m_id):
                rec = dict(by_id[rid])
                rec.pop("requestInputTokens", None)
                rec.pop("cacheWrite1h", None)
                db.connection.execute("UPDATE records SET payload=? WHERE id=?", (collector.encode(rec), rid))
            db.connection.commit()

            col2 = collector.Collector(db, self.codex, self.claude, ["codex", "claude"], budget=10)
            col2.collect()
            exp2 = db.export("", 0, 100, ["codex", "claude"])
            by_id2 = {r["id"]: r for r in exp2["records"] if r["kind"] == "usage"}
            self.assertEqual(by_id2[exact_id]["requestInputTokens"], 320000)
            self.assertEqual(by_id2[msg_5m_id]["cacheWrite1h"], 0)
        finally:
            db.connection.close()

        store = hub_mod.HubStore(self.root / "pricing_evidence_hub")
        try:
            store.upsert_node({"id": "n1", "enabled": True, "enabledProviders": ["codex", "claude"], "signingKey": "1" * 64})
            store.ingest_push({"id": "n1"}, {"records": list(by_id2.values()), "quotas": [], "liveTasks": []})
            pulled = {r["id"]: r for r in store.pull("", 0, 100)["records"]}
            self.assertEqual(pulled[exact_id]["requestInputTokens"], 320000)
            self.assertEqual(pulled[msg_5m_id]["cacheWrite1h"], 0)
            self.assertNotIn("cacheWrite1h", pulled[msg_legacy_id])
            bad_req = dict(by_id2[exact_id], requestInputTokens=319999)
            self.assertFalse(hub_mod.valid_record(bad_req))
        finally:
            store.close()

    def test_gemini_weekly_tolerates_transient_jitter_and_cross_session_redraws(self):
        state = self.root / "gem_jitter"
        ledger = collector.GeminiValuationLedger(state, self.gemini, budget=10)
        try:
            acc = collector.digest("gemini-account", "ultra@example.com")
            reset = int(self.now.timestamp()) + 5 * 86400
            t0 = self.now.timestamp() - 7200
            # 同会话跨空闲间隔 (49 分钟) 恢复的 2.69% 波动, 跨会话接力恢复及尾部微小抖动均不误判为 decreased
            samples = [
                ("s1", reset, t0 + 0, 30.19),
                ("s1", reset, t0 + 1800, 27.50),
                ("s2", reset, t0 + 1900, 2.40),
                ("s1", reset, t0 + 2700, 29.56),
                ("s3", reset, t0 + 4735, 30.26),
                ("s1", reset, t0 + 5000, 32.24),
                ("s1", reset, t0 + 5060, 32.05),
            ]
            for idx, (sess, rst, at, used) in enumerate(samples):
                ledger.connection.execute(
                    "INSERT INTO samples VALUES(?,?,?,?,?,?,?)",
                    (f"id-{idx}", sess, float(rst), at, used, "Google AI Ultra", acc)
                )
            ledger.connection.commit()
            with patch.object(collector, "load_gemini_account_context", return_value=(acc, {}, {}, {acc})):
                exported = ledger.export(include_records=False)
            self.assertEqual(len(exported["windows"]), 1)
            self.assertFalse(exported["windows"][0]["decreased"])
            self.assertAlmostEqual(exported["windows"][0]["lastUsed"], 32.24, places=2)
            self.assertAlmostEqual(exported["windows"][0]["lastAt"], t0 + 5060, places=2)

            # 同会话出现超过 3% 且终态仍未恢复的真实额度下调 (含阶梯式下滑) 时, 仍须保留 decreased=True
            reset2 = reset + 7 * 86400
            for idx, (at, used) in enumerate([(t0 + 1000, 80.0), (t0 + 1060, 78.0), (t0 + 1120, 76.0), (t0 + 3000, 74.0)]):
                ledger.connection.execute(
                    "INSERT INTO samples VALUES(?,?,?,?,?,?,?)",
                    (f"drop-{idx}", "s1", float(reset2), at, used, "Google AI Ultra", acc)
                )
            ledger.connection.commit()
            with patch.object(collector, "load_gemini_account_context", return_value=(acc, {}, {}, {acc})):
                exported2 = ledger.export(include_records=False)
            dropped = next(w for w in exported2["windows"] if abs(w["resetsAt"] - reset2) <= 2)
            self.assertTrue(dropped["decreased"])
        finally:
            ledger.connection.close()

    def test_gemini_non_statusline_sessions_infer_continuous_account_and_isolate_switch_gap(self):
        t_base = self.now - dt.timedelta(hours=4)
        acc_a = collector.digest("gemini-account", "owner-a@example.com")
        acc_b = collector.digest("gemini-account", "owner-b@example.com")

        def ts_iso(offset_sec):
            return (t_base + dt.timedelta(seconds=offset_sec)).isoformat()

        def emit_signal(cid, email, offset_sec, used_pct=10.0):
            sig_dir = self.gemini / "codexbar-usage/signals"
            sig_dir.mkdir(parents=True, exist_ok=True)
            acc = collector.digest("gemini-account", email)
            reset = int((t_base + dt.timedelta(days=5)).timestamp())
            row = {
                "type": "codexbar_signal",
                "timestamp": ts_iso(offset_sec),
                "event": "statusline",
                "id": f"sig-{offset_sec}",
                "session": collector.digest("gemini-session", cid),
                "auth": "oauth",
                "project": "Demo",
                "model": "gemini-4-carbon-high",
                "planTier": "Google AI Ultra",
                "account": acc,
                "rateLimits": {"seven_day": {"used_percentage": used_pct, "resets_at": reset}}
            }
            with (sig_dir / "2026-12-01.jsonl").open("a") as fp:
                fp.write(collector.encode(row) + "\n")
            live = self.gemini / "codexbar-usage/live-state.json"
            data = json.loads(live.read_text()) if live.is_file() else {"owners": {}}
            data["activeAccount"] = acc
            data.setdefault("owners", {})[cid] = acc
            live.write_text(collector.encode(data))

        # 首次信号前的无状态栏会话不得倒推归属; 连续确认区间内与单账号尾部的无状态栏会话自动补齐归属
        self.write_gemini_transcript("cid-pre", [
            {"step_index": 0, "source": "MODEL", "type": "PLANNER_RESPONSE",
             "created_at": ts_iso(100), "model": "gemini-4-neon-xhigh", "input_tokens": 1000, "output_tokens": 100}
        ])
        emit_signal("cid-tui-1", "owner-a@example.com", 500, used_pct=5.0)
        self.write_gemini_transcript("cid-ide-bracketed", [
            {"step_index": 0, "source": "MODEL", "type": "PLANNER_RESPONSE",
             "created_at": ts_iso(900), "model": "gemini-4-neon-xhigh", "input_tokens": 2000, "output_tokens": 200}
        ])
        emit_signal("cid-tui-2", "owner-a@example.com", 1200, used_pct=8.0)
        self.write_gemini_transcript("cid-ide-tail", [
            {"step_index": 0, "source": "MODEL", "type": "PLANNER_RESPONSE",
             "created_at": ts_iso(1500), "model": "gemini-4-carbon-high", "input_tokens": 3000, "output_tokens": 300}
        ])

        state_dir = self.root / "span_state"
        store = hub_mod.HubStore(self.root / "span_hub")
        try:
            store.upsert_node({"id": "sk203", "enabled": True, "enabledProviders": ["gemini"], "signingKey": "1" * 64})
            db = collector.Database(state_dir)
            try:
                col = collector.Collector(db, self.codex, self.claude, ["gemini"], budget=10, gemini_home=self.gemini)
                col.collect()
                exp1 = db.export("", 0, 100, ["gemini"])
            finally:
                db.connection.close()

            ledger = collector.GeminiValuationLedger(state_dir, self.gemini, budget=10)
            try:
                ledger.scan(usage_collected=True)
                val1 = ledger.export()
            finally:
                ledger.connection.close()

            self.assertEqual(val1["accountKey"], acc_a)
            valued_inputs = sorted(r["tokens"]["input"] for r in val1["records"])
            self.assertEqual(valued_inputs, [2000, 3000])

            store.ingest_push({"id": "sk203"}, {
                "records": exp1["records"], "quotas": exp1["quotas"], "liveTasks": [],
                "geminiAccountKey": acc_a, "geminiValuation": {k: val1[k] for k in ("accountScoped", "accountKey", "planTier", "windows")}
            })
            hub_val1 = store.pull("", 0, 100, gemini_account=acc_a)["geminiValuation"]
            self.assertEqual(sorted(r["tokens"]["input"] for r in hub_val1["records"]), [2000, 3000])

            # 随后切换到账号 B: 落在 (1200, 1800) 切换边界内的无状态栏会话自动撤回归属并同步清理中枢索引
            emit_signal("cid-tui-b", "owner-b@example.com", 1800, used_pct=2.0)
            db = collector.Database(state_dir)
            try:
                col = collector.Collector(db, self.codex, self.claude, ["gemini"], budget=10, gemini_home=self.gemini)
                col.collect()
                exp2 = db.export(exp1["epoch"], exp1["cursor"], 100, ["gemini"])
            finally:
                db.connection.close()

            store.ingest_push({"id": "sk203"}, {
                "records": exp2["records"], "quotas": exp2["quotas"], "liveTasks": [],
                "geminiAccountKey": acc_b
            })
            hub_val_a_after = store.pull("", 0, 100, gemini_account=acc_a)["geminiValuation"]
            self.assertEqual([r["tokens"]["input"] for r in hub_val_a_after["records"]], [2000])
        finally:
            store.close()

    def test_gemini_repeated_stagnant_reset_cannot_split_a_progressing_window(self):
        now = int(time.time()) - 3 * 86400
        real, fallback = now + 5 * 86400, now + 5 * 86400 + 13609
        account = collector.digest("gemini-account", "weekly@example.org")
        session = collector.digest("gemini-session", "main")
        other = collector.digest("gemini-session", "other")
        ledger = collector.GeminiValuationLedger(self.root / "repeated_fallback", self.gemini, budget=10)
        try:
            events = [
                (session, real, 0, 27.01, "Google AI Ultra"),
                (other, fallback, 1, 6.76, "Antigravity Starter Quota"),
                (session, real, 61, 27.14, "Google AI Ultra"),
                (session, real, 150, 27.52, "Google AI Ultra"),
                ("active:" + account, fallback, 36 * 3600, 6.76, None)
            ]
            for sid, reset, offset, used, plan in events:
                ledger._store_weekly_sample(sid, now + offset, reset, used, plan, account)
            ledger.connection.commit()
            evidence = ledger.export(include_records=False)
            self.assertEqual([w["resetsAt"] for w in evidence["windows"]], [real])
            self.assertEqual({p["resetsAt"] for p in evidence["plans"]}, {real})
            self.assertEqual(ledger.connection.execute("SELECT COUNT(*) FROM samples").fetchone()[0], len(events))
        finally:
            ledger.connection.close()

    def test_gemini_keeps_windows_without_evidence_to_displace_them(self):
        at = int(time.time())
        first = at + 5 * 86400
        alt = first + 3600
        other_account = collector.digest("gemini-account", "other@example.org")
        own = collector.digest("gemini-account", "owner@example.org")
        bridge = self.gemini / "codexbar-usage"
        bridge.mkdir(parents=True, exist_ok=True)
        (bridge / "live-state.json").write_text(json.dumps({"activeAccount": own}))
        # 每个用例独立导出, A 和 B 代表不同截止时间
        cases = {
            "no prior A": [(alt, 5, 1), (first, 10, 49), (first, 20, 50)],
            "prior A outside its week": [(first, -2 * 86400 - 1, 0), (first, 5, 48), (alt, 5, 1), (first, 10, 49), (first, 20, 50)],
            "one delayed A": [(first, 0, 50), (alt, 3, 0), (first, 4, 51), (first, 900, 51)],
            "single nonzero B": [(first, 0, 50), (alt, 3, 5), (first, 4, 51)],
            "no new high": [(first, 0, 50), (alt, 3, 5), (first, 9, 49), (first, 1000, 50)],
            "candidate progresses": [(first, 0, 20), (alt, 1, 2), (alt, 3, 3), (first, 4, 25), (first, 900, 40)],
            "expired A": [(first, 0, 20), (alt, 60, 4), (first, 5 * 86400 + 2, 24), (first, 5 * 86400 + 6, 28)],
            "same timestamp": [(first, 0, 20), (alt, 60, 0), (first, 1800, 24), (first, 1800, 30)],
            "other account gain": [(first, 0, 20), (alt, 60, 0)]
        }
        for name, events in cases.items():
            with self.subTest(name=name):
                ledger = collector.GeminiValuationLedger(self.root / name, self.gemini, budget=10)
                try:
                    for reset, offset, used in events:
                        ledger._store_weekly_sample("worker", at + offset, reset, used, None, own)
                    ledger._store_weekly_sample("other", at + 1801, first, 90, None, other_account)
                    ledger._store_weekly_sample("other", at + 1802, first, 91, None, other_account)
                    result = ledger.export(include_records=False)
                    self.assertEqual({w["resetsAt"] for w in result["windows"]}, {first, alt})
                finally:
                    ledger.connection.close()

    def test_gemini_ignores_transient_degraded_fallback_bucket_and_reverted_resets(self):
        now_ts = int(time.time())
        cid = "dddddddd-1111-2222-3333-eeeeeeeeeeee"
        email = "ultra-owner@example.com"
        acc = collector.digest("gemini-account", email)
        sess = collector.digest("gemini-session", cid)
        real_5h_reset = now_ts + 3600
        real_7d_reset = now_ts + 5 * 86400
        phantom_7d_reset = real_7d_reset + 13609

        # 1. 同一账号已有未过期 5h+7d 快照时, 临时缺失 5h 的兜底 7d 快照不得写入状态栏信号
        collector.capture_gemini(json.dumps({
            "conversation_id": cid, "cwd": "/Users/demo/CodexBar",
            "model": {"id": "gemini-4-carbon-high"}, "plan_tier": "Google AI Ultra", "email": email,
            "quota": {
                "gemini-5h": {"remaining_fraction": 0.7126, "reset_time": dt.datetime.fromtimestamp(real_5h_reset, dt.timezone.utc).isoformat()},
                "gemini-weekly": {"remaining_fraction": 0.7299, "reset_time": dt.datetime.fromtimestamp(real_7d_reset, dt.timezone.utc).isoformat()}
            }
        }).encode(), self.gemini)
        collector.capture_gemini(json.dumps({
            "conversation_id": cid, "cwd": "/Users/demo/CodexBar",
            "model": {"id": "gemini-4-carbon-high"}, "plan_tier": "Google AI Ultra", "email": email,
            "quota": {
                "gemini-weekly": {"remaining_fraction": 0.9324, "reset_time": dt.datetime.fromtimestamp(phantom_7d_reset, dt.timezone.utc).isoformat()}
            }
        }).encode(), self.gemini)

        state_dir = self.root / "degraded_bucket_state"
        ledger = collector.GeminiValuationLedger(state_dir, self.gemini, budget=10)
        try:
            ledger.scan()
            # 2. 即便旧库已落盘一段 59 秒的临时跳变并在同会话恢复回原窗口, 导出时也必须剔除该回退段
            for offset in (10, 40, 69):
                sample_at = float(now_ts + offset)
                sid = collector.digest("gemini-weekly-sample", sess, sample_at, phantom_7d_reset, 6.76)
                ledger.connection.execute(
                    "INSERT OR IGNORE INTO samples VALUES(?, ?, ?, ?, ?, ?, ?)",
                    (sid, sess, float(phantom_7d_reset), sample_at, 6.76, "Google AI Ultra", acc)
                )
            resumed_at = float(now_ts + 70)
            resumed_id = collector.digest("gemini-weekly-sample", sess, resumed_at, real_7d_reset, 27.14)
            ledger.connection.execute(
                "INSERT OR IGNORE INTO samples VALUES(?, ?, ?, ?, ?, ?, ?)",
                (resumed_id, sess, float(real_7d_reset), resumed_at, 27.14, "Google AI Ultra", acc)
            )
            ledger.connection.commit()
            exported = ledger.export(include_records=False)
        finally:
            ledger.connection.close()

        self.assertEqual(len(exported["windows"]), 1)
        self.assertAlmostEqual(exported["windows"][0]["resetsAt"], real_7d_reset, delta=2)
        self.assertAlmostEqual(exported["windows"][0]["lastUsed"], 27.14, places=2)


class ClaudeQuotaSyncTests(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.root = pathlib.Path(temp.name)
        self.now = int(time.time())
        self.token = "cbr_" + "r" * 40
        self.store = hub_mod.HubStore(self.root / "hub", read_token_hash=hub_mod.hash_read_token(self.token))
        self.addCleanup(self.store.close)
        for node in ("a", "b", "c"):
            self.configure(node)

    def configure(self, node, providers=("claude",), enabled=True):
        self.store.upsert_node({"id": node, "name": node, "enabled": enabled,
                                "signingKey": hub_mod.derive_signing_key("cbw_" + node * 40),
                                "enabledProviders": list(providers), "bridgeStatusLine": False})

    def sample(self, used, age=10, reset=3600):
        return {"used_percentage": used, "observed_at": self.now - age, "resets_at": self.now + reset}

    def push(self, node, **fields):
        payload = dict(records=[], quotas=[], liveTasks=[], **fields)
        return self.store.ingest_push({"id": node}, payload)

    def start_server(self):
        server = hub_mod.HubHTTPServer(("127.0.0.1", 0), self.store)
        thread = threading.Thread(target=server.serve_forever, args=(0.02,), daemon=True)
        thread.start()
        self.addCleanup(thread.join)
        self.addCleanup(server.server_close)
        self.addCleanup(server.shutdown)
        return f"http://127.0.0.1:{server.server_address[1]}"

    def test_management_authorization_and_explicit_opt_in(self):
        url = self.start_server() + "/v1/claude-quota"
        opener = urllib.request.build_opener(urllib.request.ProxyHandler({}))
        snapshot = {"five_hour": self.sample(35)}

        def publish(token, targets):
            headers = {"Authorization": "Bearer " + token} if token else {}
            body = json.dumps(dict(snapshot, targets=targets)).encode()
            with opener.open(urllib.request.Request(url, data=body, headers=headers), timeout=3) as reply:
                return json.load(reply)

        for token, targets, expected in [(None, ["a"], 401), ("cbw_" + "a" * 40, ["a"], 401),
                                         (self.token, ["bad-id/"], 400), (self.token, "a", 400)]:
            with self.assertRaises(urllib.error.HTTPError) as error:
                publish(token, targets)
            self.assertEqual(error.exception.code, expected)
        self.assertFalse(self.push("a", claudeQuotaSync={}).get("claudeQuotaSync"))
        self.assertTrue(publish(self.token, ["a"])["ok"])
        self.assertNotIn("claudeQuotaSync", self.push("a"))
        self.assertFalse(self.push("b", claudeQuotaSync={}).get("claudeQuotaSync"))
        self.assertEqual(self.push("a", claudeQuotaSync={})["claudeQuotaSync"], snapshot)
        self.assertTrue(publish(self.token, [])["ok"])
        self.assertFalse(self.push("a", claudeQuotaSync={}).get("claudeQuotaSync"))

    def test_channel_disable_removal_and_reuse_revoke_both_directions(self):
        for action in ("disable", "codex-only", "delete"):
            with self.subTest(action=action):
                baseline = {"five_hour": self.sample(22)}
                self.store.publish_claude_display(dict(baseline, targets=["a", "b"]))
                self.push("a", claudeQuotaSync={"five_hour": self.sample(60)})
                self.assertEqual(self.push("b", claudeQuotaSync={})["claudeQuotaSync"]["five_hour"], self.sample(60))
                if action == "delete":
                    self.store.delete_node("a")
                else:
                    self.configure("a", ["codex"] if action == "codex-only" else ["claude"], enabled=action != "disable")
                    self.assertNotIn("claudeQuotaSync", self.push("a", claudeQuotaSync={}))
                self.configure("a")
                self.assertFalse(self.push("a", claudeQuotaSync={}).get("claudeQuotaSync"))
                self.assertEqual(self.push("b", claudeQuotaSync={})["claudeQuotaSync"], baseline)

    def test_peer_redraw_rollover_and_confirmed_reset_keep_original_sample_times(self):
        self.store.publish_claude_display({"targets": ["a", "b", "c"], "five_hour": self.sample(48, 70),
                                           "seven_day": self.sample(92, 80, 86400)})
        self.push("a", claudeQuotaSync={"five_hour": self.sample(14, 50), "seven_day": self.sample(99, 60, 86400)})
        self.assertEqual(self.push("c", claudeQuotaSync={})["claudeQuotaSync"],
                         {"five_hour": self.sample(48, 70), "seven_day": self.sample(99, 60, 86400)})
        self.push("b", claudeQuotaSync={"five_hour": self.sample(1, 45, 17000)})
        self.assertEqual(self.push("c", claudeQuotaSync={})["claudeQuotaSync"]["five_hour"], self.sample(1, 45, 17000))
        for used, age in [(0, 30), (5, 10)]:
            fresh = {"five_hour": self.sample(used, age, 17000), "seven_day": self.sample(used, age, 86400),
                     "cleared_at": self.now - 30}
            self.push("b", claudeQuotaSync=fresh)
            self.push("a", claudeQuotaSync={"seven_day": self.sample(96, 40, 86400)})
            self.assertEqual(self.push("c", claudeQuotaSync={})["claudeQuotaSync"], fresh)
        self.assertTrue(all(not n["quotas"] for n in self.store.pull("", 0, 100)["nodes"]))

    def test_delayed_or_empty_peer_update_cannot_replace_newer_windows(self):
        targets = ["a", "b"]
        self.store.publish_claude_display({"targets": targets})
        snapshot = {"five_hour": self.sample(41), "seven_day": self.sample(24, 15, 86400)}
        self.push("a", claudeQuotaSync=snapshot)
        for delayed in ({"seven_day": self.sample(13, 60, 86400)}, {}):
            self.push("a", claudeQuotaSync=delayed)
            self.assertEqual(self.push("b", claudeQuotaSync={})["claudeQuotaSync"], snapshot)
        self.store.publish_claude_display({"targets": []})
        self.store.publish_claude_display({"targets": targets})
        self.assertFalse(self.push("b", claudeQuotaSync={}).get("claudeQuotaSync"))

    def test_own_confirmed_reset_blocks_pre_reset_peer_data_without_self_echo(self):
        self.store.publish_claude_display({"targets": ["a", "b"], "five_hour": self.sample(90, 90)})
        self.push("b", claudeQuotaSync={"seven_day": self.sample(92, 50, 86400)})
        fresh = {"cleared_at": self.now - 30, "seven_day": self.sample(1, 20, 86400)}
        self.assertFalse(self.push("a", claudeQuotaSync=fresh).get("claudeQuotaSync"))
        self.assertEqual(self.push("b", claudeQuotaSync={})["claudeQuotaSync"], fresh)
        updated = self.sample(4, 10)
        self.push("b", claudeQuotaSync={"five_hour": updated})
        self.assertEqual(self.push("a", claudeQuotaSync=fresh)["claudeQuotaSync"], {"five_hour": updated})

    def test_only_valid_window_fields_are_shared(self):
        self.store.publish_claude_display({"targets": ["a", "b"], "session": "private",
                                           "five_hour": dict(self.sample(0), token="private"),
                                           "seven_day": self.sample(90, 200, -20)})
        for bad in (self.sample(True), self.sample(101), self.sample(1, -3600), self.sample(8, 10, 605000)):
            self.push("a", claudeQuotaSync={"seven_day": bad, "cleared_at": self.now + 1, "sessions": ["private"]})
            self.assertEqual(self.push("b", claudeQuotaSync={})["claudeQuotaSync"], {"five_hour": self.sample(0)})
        self.push("a", claudeQuotaSync={"seven_day": dict(self.sample(2), token="private")})
        self.assertEqual(self.push("b", claudeQuotaSync={})["claudeQuotaSync"],
                         {"five_hour": self.sample(0), "seven_day": self.sample(2)})

    def test_signed_probe_only_uploads_local_samples_and_clears_disabled_sync(self):
        home = self.root / "claude"
        cache = home / "ccline/.native_usage.json"
        cache.parent.mkdir(parents=True)
        shared = home / "codexbar-usage/claude-quota.json"
        config = self.root / "config.json"
        config.write_text(json.dumps({"nodeID": "a", "signingKey": hub_mod.derive_signing_key("cbw_" + "a" * 40),
                                      "hubURL": self.start_server(), "enabledProviders": ["claude"], "bridgeStatusLine": False,
                                      "claudeHome": str(home), "codexHome": str(self.root / "codex"),
                                      "geminiHome": str(self.root / "gemini")}))
        extra = self.root / "separate"
        (extra / "ccline").mkdir(parents=True)
        (extra / "ccline/.native_usage.json").write_text(json.dumps({
            "codexbar_sync": True, "quota": {"five_hour": self.sample(98)}
        }))
        config.with_suffix(".dirs.json").write_text(json.dumps([{"provider": "claude", "path": str(extra)}]))
        agent = probe_mod.ProbeAgent(config, self.root / "state")
        self.addCleanup(agent.live.close)
        local = {"five_hour": self.sample(11, 60), "seven_day": self.sample(4, 50, 86400)}
        remote = {"five_hour": self.sample(35), "seven_day": self.sample(5, 20, 86400)}
        self.store.publish_claude_display(dict(remote, targets=["a"]))
        data = dict(sessions=["private"], quota=dict(local, token="private"))
        cache.write_text(json.dumps(data))
        with patch.object(self.store, "ingest_push", wraps=self.store.ingest_push) as ingest:
            self.assertFalse(agent.live.read_local_snapshot(["claude"]).get("claudeQuotaSync"))
            agent.push_once(force_scan=True)
            self.assertNotIn("claudeQuotaSync", ingest.call_args.args[1])
            self.assertFalse(shared.exists())
            data["codexbar_sync"] = True
            cache.write_text(json.dumps(data))
            self.assertTrue(agent.live.read_local_snapshot(["claude"])["claudeQuotaSync"])
            legacy = {"ok": True, "desiredProviders": ["claude"], "bridgeStatusLine": False}
            with patch.object(self.store, "ingest_push", return_value=legacy):
                agent.push_once(force_scan=True)
                self.assertFalse(shared.exists())
            for _ in range(2):
                agent.push_once(force_scan=True)
                payload = ingest.call_args.args[1]
                self.assertEqual(payload["claudeQuotaSync"], local)
                self.assertNotIn("private", json.dumps(payload))
                self.assertEqual({w["name"]: w["usedPercent"] for w in payload["quotas"][0]["windows"]},
                                 {"5h": 11, "7d": 4})
                self.assertEqual(json.loads(shared.read_text()), remote)
                self.assertEqual(json.loads(cache.read_text()), data)
            self.assertFalse((extra / "codexbar-usage/claude-quota.json").exists())
            with patch.object(self.store, "ingest_push", return_value=legacy):
                agent.push_once(force_scan=True)
                self.assertFalse(shared.exists())
            agent.push_once(force_scan=True)
            self.assertEqual(json.loads(shared.read_text()), remote)
            self.store.publish_claude_display({"targets": []})
            agent.push_once(force_scan=True)
            self.assertFalse(shared.exists())
            self.store.publish_claude_display(dict(remote, targets=["a"]))
            agent.push_once(force_scan=True)
            self.assertEqual(json.loads(shared.read_text()), remote)
            self.configure("a", providers=[])
            agent.push_once(force_scan=True)
            self.assertFalse(shared.exists())
            self.assertEqual(json.loads(cache.read_text()), data)


if __name__ == "__main__":
    unittest.main()

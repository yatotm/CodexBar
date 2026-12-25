import datetime as dt
import importlib.util
import json
import pathlib
import shutil
import subprocess
import sys
import tempfile
import threading
import unittest
import urllib.error
import urllib.request
from unittest import mock

ROOT = pathlib.Path(__file__).resolve().parents[1]
sys.dont_write_bytecode = True
SPEC = importlib.util.spec_from_file_location("UsageCollector", ROOT / "CodexBar/Resources/UsageCollector.py")
collector = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(collector)
SERVER_SPEC = importlib.util.spec_from_file_location("usage_server", ROOT / "Collector/server.py")
server_module = importlib.util.module_from_spec(SERVER_SPEC)
SERVER_SPEC.loader.exec_module(server_module)
NOW = dt.datetime.now(dt.timezone.utc).isoformat()


def row(kind, payload):
    return {"type": kind, "timestamp": NOW, "payload": payload}


def token_count(total):
    return row("event_msg", {"type": "token_count", "info": {"total_token_usage": {
        "input_tokens": total, "output_tokens": 2, "cached_input_tokens": 3, "total_tokens": total + 2}}})


def codex_request(identity, tokens, **context):
    return row("token_usage_record", dict(response_id=identity, usage={"input_tokens": tokens}, **context))


def codex_receipt(percentage=12, **context):
    return row("event_msg", dict(type="token_count", rate_limits={"limit_id": "codex", "plan_type": "pro",
               "secondary": {"used_percent": percentage, "window_minutes": 10080}}, **context))


def claude_message(output=5):
    return {"type": "assistant", "timestamp": NOW, "sessionId": "session-c", "uuid": "uuid-c",
            "cwd": "/private/project", "message": {"id": "message-c", "model": "claude-example",
            "content": [{"type": "text", "text": "SECRET_RESPONSE"}], "usage": {
                "input_tokens": 10, "output_tokens": output, "cache_read_input_tokens": 20,
                "cache_creation_input_tokens": 30}}}


class CollectorTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.root = pathlib.Path(self.temp.name)
        self.codex = self.root / "codex"
        self.claude = self.root / "claude"
        (self.codex / "sessions").mkdir(parents=True)
        (self.claude / "projects").mkdir(parents=True)
        self.db = collector.Database(self.root / "state")

    def tearDown(self):
        self.db.connection.close()
        self.temp.cleanup()

    def write(self, rows, path=None, append=False):
        path = path or self.codex / "sessions/a.jsonl"
        path.parent.mkdir(parents=True, exist_ok=True)
        with path.open("a" if append else "w") as stream:
            for value in rows:
                stream.write(json.dumps(value) + "\n")
        return path

    def scan(self):
        value = collector.Collector(self.db, self.codex, self.claude, ["codex", "claude"], budget=10)
        value.collect()
        return value

    def records(self, kind="usage"):
        return [json.loads(r[0]) for r in self.db.connection.execute("SELECT payload FROM records")
                if json.loads(r[0])["kind"] == kind]

    def test_claude_only_uses_native_cache_and_ignores_shared_display(self):
        now = int(dt.datetime.now(dt.timezone.utc).timestamp())
        directory = self.claude / "ccline"
        directory.mkdir()
        (directory / ".api_usage_cache.json").write_text(json.dumps({
            "five_hour_utilization": 53.5, "seven_day_utilization": 90,
            "resets_at": dt.datetime.fromtimestamp(now + 86400, dt.timezone.utc).isoformat(), "cached_at": NOW
        }))
        bridge = self.claude / "codexbar-usage"
        bridge.mkdir()
        (bridge / "claude-quota.json").write_text(json.dumps({
            "five_hour": {"used_percentage": 92, "observed_at": now, "resets_at": now + 3600}
        }))
        self.assertNotIn("claude", self.scan().quotas)
        self.assertEqual(collector.scan_claude_weekly_windows(self.claude, directory=self.root / "state")["windows"], [])
        (directory / ".native_usage.json").write_text(json.dumps({"quota": {
            "five_hour": {"used_percentage": 35, "observed_at": now - 5, "resets_at": now + 3600},
            "seven_day": {"used_percentage": 5.5, "observed_at": now - 20, "resets_at": now + 86400}},
            "secret": "DO_NOT_EXPORT"}))
        quota = self.scan().quotas["claude"]
        self.assertEqual(quota["observedAt"], now - 5)
        self.assertEqual(quota["windows"][0]["usedPercent"], 35)
        self.assertEqual(quota["windows"][1]["observedAt"], now - 20)
        self.assertEqual(quota["windows"][1]["usedPercent"], 5.5)
        self.assertNotIn("DO_NOT_EXPORT", json.dumps(self.db.export("", 0, 3000)))

    def test_claude_partial_windows_do_not_retime_or_regress_the_other_window(self):
        now = int(dt.datetime.now(dt.timezone.utc).timestamp())
        value = collector.Collector(self.db, self.codex, self.claude, ["claude"])
        def observe(age, five=None, week=None):
            windows = {}
            for key, used, duration in [("five_hour", five, 900), ("seven_day", week, 86400)]:
                if used is not None:
                    windows[key] = {"used_percentage": used, "resets_at": now + duration}
            value.observe_quota("claude", windows, now - age)
        observe(90, 30, 2)
        observe(60, week=5)
        observe(30, 30, 4)
        observe(1, 2, 1)
        observe(-30, 100, 100)
        value.observe_quota("claude", {"five_hour": {"used_percentage": 99, "resets_at": now + 36000}}, now)
        sample = value.quotas["claude"]
        self.assertEqual(sample["observedAt"], now - 60)
        self.assertEqual(sample["windows"], [
            {"name": "5h", "usedPercent": 30, "resetsAt": now + 900, "observedAt": now - 90},
            {"name": "7d", "usedPercent": 5, "resetsAt": now + 86400}
        ])

    def test_same_week_reset_ignores_other_session_redraws_and_older_files(self):
        now = int(dt.datetime.now(dt.timezone.utc).timestamp())
        def sample(session, age, used, short=None):
            limits = {"seven_day": {"used_percentage": used, "resets_at": now + 86400}}
            if short is not None:
                limits["five_hour"] = {"used_percentage": short, "resets_at": now + 3600}
            return {"type": "codexbar_signal", "event": "statusline", "session": session * 64,
                    "timestamp": dt.datetime.fromtimestamp(now - age, dt.timezone.utc).isoformat(),
                    "rateLimits": limits}
        root = self.claude / "codexbar-usage/signals"
        self.write([sample("a", 86400, 96)], root / "01.jsonl")
        current = self.write([sample("b", 600, 96), sample("c", 595, 92), sample("a", 590, 99, 75),
                              sample("a", 500, 0, 0), sample("b", 490, 96), sample("c", 470, 92),
                              sample("a", 400, 1, 4), sample("a", 80, 5, 38)], root / "02.jsonl")
        for _ in range(2):
            quota = self.scan().quotas["claude"]
            self.assertEqual([w["usedPercent"] for w in quota["windows"]], [38, 5])
            self.assertEqual(quota["observedAt"], now - 80)
            self.write([sample("b", 10, 96), sample("c", 5, 92)], current, append=True)

    def test_gemini_missing_short_only_keeps_a_known_expired_window_for_the_same_account(self):
        previous = {"provider": "gemini", "accountKey": "a", "observedAt": 80,
                    "windows": [{"name": "5h", "usedPercent": 83, "resetsAt": 99}]}
        latest = {"provider": "gemini", "accountKey": "a", "observedAt": 100,
                  "windows": [{"name": "7d", "usedPercent": 26, "resetsAt": 1000}]}
        self.assertEqual(collector.keep_expired_gemini_window(latest, previous, 100)["windows"][0],
                         dict(previous["windows"][0], observedAt=80))
        other = dict(latest, accountKey="b")
        self.assertEqual(collector.keep_expired_gemini_window(other, previous, 100), other)

    def test_nanosecond_cache_timestamp_supports_older_python(self):
        value = collector.timestamp("2026-09-09T04:16:26.569515188+00:00")
        self.assertEqual(value, dt.datetime(2026, 9, 9, 4, 16, 26, 569515, tzinfo=dt.timezone.utc))

    def test_native_claude_reset_survives_newer_incomplete_cache_and_incremental_scan(self):
        now = int(dt.datetime.now(dt.timezone.utc).timestamp())
        reset = now + 3600
        cache = self.claude / "ccline/.api_usage_cache.json"
        cache.parent.mkdir()
        cache.write_text(json.dumps({"five_hour_utilization": 50, "seven_day_utilization": 10,
            "resets_at": dt.datetime.fromtimestamp(now + 6 * 86400, dt.timezone.utc).isoformat(),
            "cached_at": dt.datetime.fromtimestamp(now - 5, dt.timezone.utc).isoformat()}))
        self.write([{"type": "codexbar_signal", "event": "statusline", "session": "a" * 64,
            "timestamp": dt.datetime.fromtimestamp(now - 10, dt.timezone.utc).isoformat(),
            "rateLimits": {"five_hour": {"used_percentage": 23, "resets_at": reset},
                           "seven_day": {"used_percentage": 9, "resets_at": now + 6 * 86400}}}],
            self.claude / "codexbar-usage/signals/native.jsonl")
        for _ in range(2):
            quota = self.scan().quotas["claude"]
            self.assertEqual(quota["observedAt"], now - 10)
            self.assertEqual(quota["windows"][0], {"name": "5h", "usedPercent": 23, "resetsAt": reset})
            self.assertEqual(quota["windows"][1]["usedPercent"], 9)
        self.assertEqual(set(quota), {"provider", "observedAt", "windows"})

    def test_expired_native_window_only_yields_to_data_observed_after_reset(self):
        now = int(dt.datetime.now(dt.timezone.utc).timestamp())
        value = collector.Collector(self.db, self.codex, self.claude, ["claude"])
        value.observe_quota("claude", {"five_hour": {"used_percentage": 80, "resets_at": now - 1}}, now - 30)
        value.observe_quota("claude", {"five_hour": {"used_percentage": 90}}, now - 10)
        self.assertEqual(value.quotas["claude"]["windows"][0]["resetsAt"], now - 1)
        value.observe_quota("claude", {"five_hour": {"used_percentage": 0}}, now)
        self.assertIsNone(value.quotas["claude"]["windows"][0]["resetsAt"])
        self.assertEqual(value.quotas["claude"]["observedAt"], now)

    def test_new_native_window_replaces_previous_complete_snapshot(self):
        now = int(dt.datetime.now(dt.timezone.utc).timestamp())
        value = collector.Collector(self.db, self.codex, self.claude, ["claude"])
        value.observe_quota("claude", {"five_hour": {"used_percentage": 80, "resets_at": now + 100}}, now - 20)
        value.observe_quota("claude", {"five_hour": {"used_percentage": 1, "resets_at": now + 18000}}, now - 1)
        self.assertEqual(value.quotas["claude"]["windows"][0], {"name": "5h", "usedPercent": 1, "resetsAt": now + 18000})
        value.observe_quota("codex", {"five_hour": {"used_percentage": 80, "resets_at": now + 100}}, now - 20)
        value.observe_quota("codex", {"five_hour": {"used_percentage": 90}}, now - 1)
        self.assertIsNone(value.quotas["codex"]["windows"][0]["resetsAt"])

    def test_claude_reset_window_survives_later_stale_session_redraws(self):
        now = int(dt.datetime.now(dt.timezone.utc).timestamp())
        old_reset, new_reset, week_reset = now + 3600, now + 7200, now + 3 * 86400

        def signal(session, observed, reset, used, weekly_used):
            return {"type": "codexbar_signal", "event": "statusline", "session": session * 64,
                    "timestamp": dt.datetime.fromtimestamp(observed, dt.timezone.utc).isoformat(),
                    "rateLimits": {"five_hour": {"used_percentage": used, "resets_at": reset},
                                   "seven_day": {"used_percentage": weekly_used, "resets_at": week_reset}}}

        self.write([signal("a", now - 30, new_reset, 3, 0)], self.claude / "codexbar-usage/signals/a.jsonl")
        stale = self.write([signal("b", now - 20, old_reset, 35, 98)], self.claude / "codexbar-usage/signals/z.jsonl")
        for observed in (now - 10, now - 5):
            self.write([signal("b", observed, old_reset, 35, 98)], stale, append=True)
            quota = self.scan().quotas["claude"]
            self.assertEqual(quota["observedAt"], now - 30)
            self.assertEqual(quota["windows"], [{"name": "5h", "usedPercent": 3, "resetsAt": new_reset},
                                                {"name": "7d", "usedPercent": 0, "resetsAt": week_reset}])

        self.write([signal("a", now - 1, new_reset, 4, 1)], self.claude / "codexbar-usage/signals/a.jsonl", append=True)
        quota = self.scan().quotas["claude"]
        self.assertEqual(quota["observedAt"], now - 1)
        self.assertEqual([w["usedPercent"] for w in quota["windows"]], [4, 1])

    def test_claude_weekly_history_reconciles_redraws_and_resumes_from_cache(self):
        now = int(dt.datetime.now(dt.timezone.utc).timestamp())
        reset = now + 86400
        def signal(session, seconds, used):
            return {"event": "statusline", "session": session,
                    "timestamp": dt.datetime.fromtimestamp(now + seconds, dt.timezone.utc).isoformat(),
                    "rateLimits": {"seven_day": {"used_percentage": used, "resets_at": reset}}}
        path = self.write([signal("a", -500, 80), signal("b", -490, 91),
                           signal("a", -200, 80), signal("a", -190, 80)], self.claude / "codexbar-usage/signals/day.jsonl")
        def read(budget=4):
            return collector.scan_claude_weekly_windows(self.claude, budget, self.root / "state")
        self.assertFalse(read(0)["complete"])
        first = read()
        self.assertTrue(first["complete"])
        self.assertEqual(first["records"], [])
        self.assertEqual([p["used"] for p in first["windows"][0]["observations"]], [80, 91])
        self.assertFalse(first["windows"][0]["decreased"])
        with mock.patch.object(collector.ClaudeWeeklyLedger, "observe", side_effect=AssertionError("重复读取")):
            self.assertEqual(read()["windows"], first["windows"])
        self.write([signal("b", -180, 70), signal("b", -8, 70)], path, append=True)
        last = read()["windows"][0]
        self.assertEqual((last["maxUsed"], last["lastUsed"], last["decreased"]), (91, 70, True))

    def test_claude_weekly_rollover_survives_redraw_with_same_five_hour_window(self):
        now = int(dt.datetime.now(dt.timezone.utc).timestamp())
        value = collector.Collector(self.db, self.codex, self.claude, ["claude"])
        for observed, weekly_reset, used in [(now - 20, now + 7 * 86400, 0), (now - 1, now - 10, 98)]:
            value.observe_quota("claude", {"five_hour": {"used_percentage": 3, "resets_at": now + 3600},
                                           "seven_day": {"used_percentage": used, "resets_at": weekly_reset}}, observed)
        self.assertEqual(value.quotas["claude"]["observedAt"], now - 20)
        self.assertEqual(value.quotas["claude"]["windows"][1]["usedPercent"], 0)

    def test_current_codex_authentication_exports_only_the_mode(self):
        auth = self.codex / "auth.json"
        auth.write_text(json.dumps({"auth_mode": "chatgpt", "tokens": {"access_token": "PRIVATE_CREDENTIAL"}}))
        self.assertEqual(collector.codex_authentication_type(self.codex), "oauth")
        auth.write_text(json.dumps({"auth_mode": "apikey", "OPENAI_API_KEY": "PRIVATE_CREDENTIAL"}))
        self.assertEqual(collector.codex_authentication_type(self.codex), "api")
        auth.write_text('{"tokens":{}}')
        self.assertEqual(collector.codex_authentication_type(self.codex), "unknown")

    def test_claude_cache_rejects_symlinks_and_future_observations(self):
        directory = self.claude / "ccline"
        directory.mkdir()
        target = self.root / "outside.json"
        target.write_text(json.dumps({"quota": {"five_hour": {"used_percentage": 50, "observed_at": 10, "resets_at": 100}}}))
        cache = directory / ".native_usage.json"
        cache.symlink_to(target)
        self.assertNotIn("claude", self.scan().quotas)
        cache.unlink()
        cache.write_text(json.dumps({"quota": {"five_hour": {"used_percentage": 50,
                                     "observed_at": 2100000000, "resets_at": 2100003600}}}))
        self.assertNotIn("claude", self.scan().quotas)

    def test_cumulative_duplicates_and_incremental_tail(self):
        self.write([row("session_meta", {"id": "s"}), token_count(10), token_count(10), token_count(20)])
        self.scan()
        self.assertEqual(sum(r["input"] for r in self.records()), 20)
        revision = self.db.get("revision")
        self.scan()
        self.assertEqual(self.db.get("revision"), revision)
        self.write([token_count(25)], append=True)
        self.scan()
        self.assertEqual(sum(r["input"] for r in self.records()), 25)

    def test_exact_usage_is_not_added_again_as_cumulative(self):
        value = row("token_usage_record", {"response_id": "response", "usage": {"input_tokens": 10, "output_tokens": 2}})
        self.write([row("session_meta", {"id": "s"}), value, value, token_count(10)])
        self.scan()
        self.assertEqual(len(self.records()), 1)
        self.assertEqual(self.records()[0]["input"], 10)

    def test_legacy_counter_rollback_does_not_double_count(self):
        self.write([token_count(30), token_count(10), token_count(35)])
        result = self.scan()
        self.assertEqual(sum(r["input"] for r in self.records()), 35)
        self.assertTrue(any("回退" in warning for warning in result.warnings))

    def test_partial_line_is_consumed_only_after_newline(self):
        path = self.write([row("session_meta", {"id": "s"})])
        with path.open("a") as stream:
            stream.write(json.dumps(token_count(15)))
        self.scan()
        self.assertEqual(self.records(), [])
        with path.open("a") as stream:
            stream.write("\n")
        self.scan()
        self.assertEqual(sum(r["input"] for r in self.records()), 15)

    def test_archived_copy_is_deduplicated(self):
        original = self.write([row("session_meta", {"id": "s"}), token_count(10)])
        archive = self.codex / "archived_sessions/a.jsonl"
        archive.parent.mkdir()
        shutil.copyfile(original, archive)
        self.scan()
        self.assertEqual(sum(r["input"] for r in self.records()), 10)

    def test_api_home_and_oauth_home_share_usage_without_sharing_quota(self):
        extra = self.root / "api-home"
        oauth = [row("session_meta", {"id": "first", "model_provider": "openai"}),
                 row("turn_context", {"turn_id": "first-turn", "model": "first-model"}),
                 codex_request("subscription", 12, turn_id="first-turn"), codex_receipt()]
        api = [row("session_meta", {"id": "second", "model_provider": "PRIVATE_PROVIDER"}),
               row("turn_context", {"turn_id": "second-turn", "model": "second-model"}),
               codex_request("api", 23, turn_id="second-turn"), codex_receipt(88)]
        self.write(oauth)
        self.write(api, extra / "sessions/api.jsonl")
        self.write(api, extra / "archived_sessions/api.jsonl")
        self.write([codex_request("subscription", 12)], extra / "sessions/copied.jsonl")
        (extra / "auth.json").write_text('{"auth_mode":"chatgpt"}')
        col = collector.Collector(self.db, self.codex, self.claude, ["codex"], codex_api_homes=(self.codex, extra, extra))
        self.assertEqual(col.codex_api_homes, [extra.resolve()])
        with mock.patch.object(collector, "codex_authentication_type", side_effect=AssertionError("历史记录不使用当前身份")):
            col.collect()
        self.assertCountEqual([(r["auth"], r["model"], r["input"]) for r in self.records()],
                              [("oauth", "first-model", 12), ("api", "second-model", 23)])
        self.assertEqual(col.quotas["codex"]["windows"][0]["usedPercent"], 12)
        self.assertNotIn("PRIVATE_PROVIDER", str(self.db.connection.execute("SELECT state FROM files").fetchall()))
        epoch, revision = self.db.get("epoch"), self.db.get("revision")
        col.collect()
        self.assertEqual((self.db.get("epoch"), self.db.get("revision")), (epoch, revision))

    def test_additional_directory_options_validate_and_resolve_on_the_target(self):
        defaults = dict(codex=self.codex, claude=self.claude, gemini=self.root / "default-gemini")
        extra = self.root / "API or OAuth ' arbitrary"
        extra.mkdir()
        alias = self.root / "alias"
        alias.symlink_to(extra, target_is_directory=True)
        with mock.patch.dict("os.environ", {"HOME": str(self.root)}):
            entries = collector.parse_additional_dirs(json.dumps([
                {"provider": "codex", "path": str(self.codex), "isAPIOnly": True},
                {"provider": "codex", "path": "~/alias"},
                {"provider": "codex", "path": str(extra)},
                {"provider": "claude", "path": str(extra)},
                {"provider": "gemini", "path": "~/future directory"},
            ]))
            paths = collector.additional_home_paths(defaults, entries)
            self.assertEqual(paths, {"codex": [(extra.resolve(), False)], "claude": [(extra.resolve(), False)],
                                     "gemini": [((self.root / "future directory").resolve(), False)]})
            with self.assertRaises(ValueError):
                collector.additional_home_paths(defaults, entries + [dict(provider="codex", path="~/alias", isAPIOnly=True)])
        for invalid in ("null", "{}", "[42]", "[", json.dumps([{"provider": "unknown", "path": "/ok"}]),
                        json.dumps([{"provider": "codex", "path": "relative"}]),
                        json.dumps([{"provider": "codex", "path": "~/a\nb"}]),
                        json.dumps([{"provider": "codex", "path": "/ok", "isAPIOnly": 1}]),
                        json.dumps([{"provider": "claude", "path": "/ok", "isAPIOnly": True}]),
                        json.dumps([{"provider": "gemini", "path": "/ok", "other": 1}]),
                        json.dumps([{"provider": "gemini", "path": "/ok"}] * 65)):
            with self.subTest(invalid=invalid[:50]), self.assertRaises(ValueError):
                collector.parse_additional_dirs(invalid)

    def test_custom_directories_collect_all_tools_with_primary_only_subscription_evidence(self):
        primary_gemini = self.root / "primary-gemini"
        extra_codex = self.root / "arbitrary OAuth directory"
        extra_claude = self.root / "additional Claude"
        extra_gemini = self.root / "additional Gemini"
        primary_id, extra_id = "main-thread", "secondary-thread"
        self.write([row("session_meta", dict(id=primary_id, model_provider="openai")),
                    row("turn_context", dict(turn_id=primary_id, model="primary")), codex_request("shared", 60, turn_id=primary_id),
                    codex_receipt(12)])
        self.write([row("session_meta", dict(id=extra_id, model_provider="openai")),
                    row("turn_context", dict(turn_id=extra_id, model="secondary")), codex_request("extra", 50, turn_id=extra_id),
                    codex_receipt(92), codex_request("shared", 700, turn_id=extra_id)], extra_codex / "archived_sessions/a.jsonl")
        self.write([claude_message(7)], self.claude / "projects/a.jsonl")
        claude_rows = [claude_message(500)]
        for mode in ("api", "oauth", "unknown"):
            item = claude_message(12)
            item["message"]["id"] = "other-" + mode
            if mode != "unknown":
                item["auth"] = mode
            claude_rows.append(item)
        self.write(claude_rows, extra_claude / "projects/other.jsonl")

        def signal(home, cid, plan, percent):
            account = collector.digest("gemini-account", plan)
            self.write([dict(type="codexbar_signal", event="statusline", timestamp=NOW, auth="oauth", planTier=plan,
                             account=account, session=collector.digest("gemini-session", cid),
                             rateLimits={"seven_day": {"used_percentage": percent, "resets_at": int(dt.datetime.now().timestamp()) + 86400}})],
                       home / "codexbar-usage/signals" / (NOW[:10] + ".jsonl"))

        def transcript(home, cid, count, explicit=True):
            item = dict(type="PLANNER_RESPONSE", step_index=4, created_at=NOW, model="gemini-model", input_tokens=count)
            if explicit:
                item["auth"] = "oauth"
            self.write([item], home / "brain" / cid / ".system_generated/logs/transcript.jsonl")

        signal(primary_gemini, primary_id, "primary-plan", 18)
        signal(extra_gemini, extra_id, "other-plan", 96)
        transcript(primary_gemini, primary_id, 40)
        transcript(extra_gemini, primary_id, 900)
        owners = extra_gemini / "cache/statusline_v2_cache.json"
        owners.parent.mkdir()
        owners.write_text(json.dumps({"owners": {extra_id: "other@example.invalid"}}))
        transcript(extra_gemini, extra_id, 80, explicit=False)
        transcript(extra_gemini, "no-evidence", 9, explicit=False)
        dirs = [dict(provider=provider, path=str(path)) for provider, path in
                (("codex", extra_codex), ("claude", extra_claude), ("gemini", extra_gemini))]
        command = [sys.executable, "-B", collector.__file__, "collect", "--state-dir", str(self.db.directory),
                   "--codex-home", str(self.codex), "--claude-home", str(self.claude), "--gemini-home", str(primary_gemini),
                   "--providers", "codex,claude,gemini", "--additional-dirs", json.dumps(dirs)]
        result = json.loads(subprocess.check_output(command))
        usage = [r for r in result["records"] if r["kind"] == "usage"]
        self.assertCountEqual([(r["auth"], r["input"], r["subscriptionEligible"]) for r in usage if r["provider"] == "codex"],
                              [("oauth", 60, True), ("oauth", 50, False)])
        self.assertCountEqual([(r["auth"], r["output"], r["subscriptionEligible"]) for r in usage if r["provider"] == "claude"],
                              [("oauth", 7, True), ("api", 12, False), ("oauth", 12, False), ("unknown", 12, False)])
        self.assertCountEqual([(r["input"], r["auth"], r["subscriptionEligible"], r.get("accountKey"))
                               for r in usage if r["provider"] == "gemini"],
                              [(40, "oauth", True, collector.digest("gemini-account", "primary-plan")),
                               (80, "oauth", False, None), (9, "unknown", False, None)])
        self.assertEqual(result["geminiPlan"], "primary-plan")
        self.assertEqual({q["provider"]: q["windows"][0]["usedPercent"] for q in result["quotas"]}, {"codex": 12, "gemini": 18})
        self.assertNotIn(str(self.root), json.dumps(result))
        previous = (result["epoch"], result["cursor"])
        second = json.loads(subprocess.check_output(command))
        self.assertEqual((second["epoch"], second["cursor"]), previous)

    def test_directory_role_replay_preserves_ids_and_prefers_primary_in_both_orders(self):
        extra = self.root / "other-home"
        self.write([row("session_meta", dict(id="secondary")), codex_request("promoted", 190), codex_request("changes", 10)],
                   extra / "sessions/secondary.jsonl")
        def collect(role):
            dirs = [] if role is None else [dict(provider="codex", path=str(extra), isAPIOnly=role)]
            collector.Collector(self.db, self.codex, self.claude, ["codex"], additional_dirs=dirs).collect()
            return {r["id"]: (r["input"], r["auth"], r["subscriptionEligible"]) for r in self.records()}
        promoted = collector.digest("codex", "usage", "promoted")
        changes = collector.digest("codex", "usage", "changes")
        self.assertEqual(collect(True), {promoted: (190, "api", False), changes: (10, "api", False)})
        epoch = self.db.get("epoch")
        self.write([row("session_meta", dict(id="primary", auth_mode="chatgpt")), codex_request("promoted", 18)])
        self.assertEqual(collect(False), {promoted: (18, "oauth", True), changes: (10, "unknown", False)})
        self.assertEqual(collect(True), {promoted: (18, "oauth", True), changes: (10, "api", False)})
        self.write([codex_request("after-removal", 99)], extra / "sessions/secondary.jsonl", append=True)
        self.assertEqual(collect(None), {promoted: (18, "oauth", True), changes: (10, "api", False)})
        self.assertEqual(self.db.get("epoch"), epoch)

    def test_legacy_api_directory_checkpoint_replays_with_explicit_extra_role(self):
        extra = self.root / "legacy-home"
        path = self.write([row("session_meta", dict(id="old")), codex_request("old-api", 88)], extra / "sessions/old.jsonl")
        col = collector.Collector(self.db, self.codex, self.claude, ["codex"])
        col.scan_file(path, "codex", api_home=True)
        old = self.records()[0]
        old.pop("subscriptionEligible")
        self.db.connection.execute("UPDATE records SET payload=? WHERE id=?", (collector.encode(old), old["id"]))
        self.db.connection.commit()
        epoch, cursor = self.db.get("epoch"), int(self.db.get("revision"))
        dirs = [dict(provider="codex", path=str(extra), isAPIOnly=True)]
        collector.Collector(self.db, self.codex, self.claude, ["codex"], additional_dirs=dirs).collect()
        delta = self.db.export(epoch, cursor, 100)
        self.assertFalse(delta["reset"])
        self.assertEqual(delta["records"], [dict(old, subscriptionEligible=False)])

    def test_delayed_codex_responses_keep_turn_identity_and_model(self):
        self.write([
            row("session_meta", {"id": "s", "model_provider": "openai"}),
            row("turn_context", {"turn_id": "old", "model": "old-model"}),
            codex_request("unconfirmed-old", 10, turn_id="old"),
            row("event_msg", {"type": "thread_settings_applied", "thread_settings": {"model_provider_id": "PRIVATE_PROVIDER", "auth_mode": "apikey"}}),
            row("turn_context", {"turn_id": "key", "model": "api-model"}),
            codex_request("api", 20, turn_id="key"),
            row("turn_context", {"turn_id": "fresh", "model_provider": "openai", "model": "fresh-model"}),
            codex_request("late-api", 21, turn_id="key"), codex_receipt(83),
            codex_request("unconfirmed-fresh", 30, turn_id="fresh"),
            codex_request("confirmed-fresh", 31, turn_id="fresh"), codex_receipt(13),
            codex_request("explicit-api", 32, turn_id="fresh", auth_mode="api_key"), codex_receipt(92),
            codex_request("late-old", 11, turn_id="old"),
            codex_request("unseen-turn", 90, turn_id="never-seen"),
        ])
        result = self.scan()
        got = {r["input"]: (r["auth"], r["model"]) for r in self.records()}
        self.assertEqual(got, {10: ("unknown", "old-model"), 11: ("unknown", "old-model"),
                               20: ("api", "api-model"), 21: ("api", "api-model"), 30: ("unknown", "fresh-model"),
                               31: ("oauth", "fresh-model"), 32: ("api", "fresh-model"), 90: ("unknown", "未知")})
        self.assertEqual(result.quotas["codex"]["windows"][0]["usedPercent"], 13)

    def test_receipt_without_turn_does_not_identify_the_next_request(self):
        self.write([row("session_meta", {"id": "s", "model_provider": "openai"}), codex_request("one", 10),
                    codex_receipt(), codex_request("two", 20)])
        self.write([row("session_meta", {"id": "other", "auth_mode": "chatgptAuthTokens"}),
                    codex_request("three", 30, turn_id="otherwise-unseen-1"),
                    codex_request("four", 40, turn_id="otherwise-unseen-2")], self.codex / "sessions/meta.jsonl")
        self.scan()
        self.assertEqual({r["input"]: r["auth"] for r in self.records()}, {10: "oauth", 20: "unknown", 30: "oauth", 40: "oauth"})

    def test_cli_extra_home_is_excluded_from_subscription_ledgers(self):
        extra = self.root / "api"
        reset = int(dt.datetime.now(dt.timezone.utc).timestamp()) + 86400
        for home, value in [(self.codex, 12), (extra, 88)]:
            receipt = codex_receipt(value)
            receipt["payload"]["rate_limits"]["secondary"]["resets_at"] = reset
            self.write([row("session_meta", {"id": str(value), "model_provider": "openai"}),
                        row("turn_context", {"turn_id": str(value), "model": "model"}),
                        codex_request(str(value), value, turn_id=str(value)), receipt],
                       home / "sessions/a.jsonl")
        common = ["--state-dir", str(self.root / "cli-cache"), "--codex-home", str(self.codex), "--codex-api-home", str(extra),
                  "--claude-home", str(self.claude), "--providers", "codex"]
        def run(command, *options):
            result = subprocess.run([sys.executable, "-B", collector.__file__, command, *common, *options],
                                    check=True, capture_output=True)
            return json.loads(result.stdout)
        ordinary = run("collect", "--include-auth-type")
        self.assertEqual(ordinary["currentCodexAuthentication"], "unknown")
        self.assertEqual({r["input"]: r["auth"] for r in ordinary["records"] if r["kind"] == "usage"}, {12: "oauth", 88: "api"})
        self.assertEqual(ordinary["quotas"][0]["windows"][0]["usedPercent"], 12)
        self.assertEqual([r["tokens"]["input"] for r in run("token-history", "--account-key", "a" * 64)["records"]], [12])
        self.assertEqual([w["maxUsed"] for w in run("quota-history")["windows"]], [12])

    def test_codex_backfill_keeps_legacy_ids_and_newer_activity(self):
        cumulative = token_count(100)
        earlier = row("event_msg", {"type": "task_started", "turn_id": "start"})
        path = self.write([row("turn_context", {"model": "model", "auth_mode": "apiKey"}), cumulative, earlier])
        legacy_file = collector.digest(str(path))
        state = {"provider": "codex", "session": legacy_file, "model": "model", "auth": "unknown"}
        old = collector.Collector(self.db, self.codex, self.claude, ["codex"])
        stamp = collector.timestamp(NOW)
        total = cumulative["payload"]["info"]["total_token_usage"]
        old.emit_codex_usage(state, collector.digest(legacy_file, "cumulative", total), total, stamp)
        old.emit(state, "activity", legacy_file, stamp + dt.timedelta(seconds=1), state="completed")
        old.emit_codex_usage(dict(state, auth="oauth"), "lost-log", {"input_tokens": 1}, stamp)
        stat = path.stat()
        self.db.connection.execute("INSERT INTO files VALUES(?,?,?,?,?)",
                                   (legacy_file, str(stat.st_dev) + ":" + str(stat.st_ino), stat.st_size, "",
                                    json.dumps(dict(state, mtimeNs=stat.st_mtime_ns))))
        self.db.connection.commit()
        before = {r["id"] for r in self.records()}
        old_cursor = int(self.db.get("revision"))
        epoch = self.db.get("epoch")
        self.scan()
        self.assertEqual({r["id"] for r in self.records()}, before)
        self.assertEqual({r["input"]: r["auth"] for r in self.records()}, {100: "api", 1: "oauth"})
        self.assertEqual(self.records("activity")[0]["state"], "completed")
        export = self.db.export(epoch, old_cursor, 100)
        self.assertFalse(export["reset"])
        self.assertTrue(any(r["kind"] == "usage" and r["auth"] == "api" for r in export["records"]))
        revision = self.db.get("revision")
        self.scan()
        self.assertEqual(self.db.get("revision"), revision)

    def test_slow_primary_home_does_not_consume_api_home_budget(self):
        extra = self.root / "extra"
        self.write([codex_request("primary", 10)])
        self.write([codex_request("extra", 20)], extra / "sessions/extra.jsonl")
        clock = [0.0]
        with mock.patch.object(collector.time, "monotonic", side_effect=lambda: clock[0]):
            col = collector.Collector(self.db, self.codex, self.claude, ["codex"], budget=5, codex_api_homes=(extra,))
            scan_file = col.scan_file
            def slow_primary(path, provider, **opts):
                scan_file(path, provider, **opts)
                if not opts["api_home"]:
                    clock[0] = col.deadline + 0.001
            with mock.patch.object(col, "scan_file", side_effect=slow_primary):
                col.collect()
        self.assertEqual({r["input"]: r["auth"] for r in self.records()}, {10: "unknown", 20: "api"})

    def test_claude_streaming_and_cache_accounting(self):
        self.write([claude_message(1), claude_message(5), claude_message(3)], self.claude / "projects/a.jsonl")
        self.scan()
        records = self.records()
        self.assertEqual(len(records), 1)
        self.assertEqual(records[0]["output"], 5)
        self.assertEqual(sum(records[0][k] for k in ("input", "output", "cacheRead", "cacheWrite")), 65)

    def test_claude_speed_requires_request_evidence_and_survives_streaming(self):
        def message(identity, speed, out):
            value = claude_message(out)
            value["fast_mode"] = True
            value["message"].update(id=identity, model="claude-opus-5-6")
            if speed is not None:
                value["message"]["usage"]["speed"] = speed
            return value
        self.write([message("a", "fast", 1), message("a", None, 23), message("b", "standard", 15),
                    message("c", None, 17), message("d", "private", 31)], self.claude / "projects/usage.jsonl")
        self.scan()
        self.assertEqual({r["output"]: r.get("speed") for r in self.records()}, {23: "fast", 15: "standard", 17: None, 31: None})

    def test_codex_daily_speed_follows_turn_and_explicit_request(self):
        self.write([row("session_meta", {"id": "thread", "model": "gpt-6.2-sol"}),
                    row("event_msg", {"type": "thread_settings_applied", "thread_settings": {"service_tier": "priority"}}),
                    row("turn_context", {"turn_id": "first"}),
                    codex_request("a", 10, turn_id="first"),
                    row("event_msg", {"type": "thread_settings_applied", "thread_settings": {"service_tier": "default"}}),
                    codex_request("b", 12, turn_id="first"),
                    row("turn_context", {"turn_id": "second"}),
                    codex_request("c", 14, turn_id="second"),
                    codex_request("d", 16, turn_id="second", service_tier="fast")])
        self.scan()
        self.assertEqual({r["input"]: r.get("speed") for r in self.records()}, {10: "fast", 12: "fast", 14: "standard", 16: "fast"})

    def test_prompt_tool_and_credentials_are_not_exported(self):
        message = claude_message()
        message["message"]["content"].append({"type": "tool_use", "id": "tool1", "input": {"key": "SECRET_TOOL"}})
        self.write([message], self.claude / "projects/a.jsonl")
        (self.codex / "auth.json").write_text("SECRET_AUTH")
        with mock.patch("socket.socket", side_effect=AssertionError("采集不应联网")):
            self.scan()
        dump = json.dumps(self.db.export("", 0, 100))
        for private in ("SECRET_RESPONSE", "SECRET_TOOL", "SECRET_AUTH", "session-c", "/private/"):
            self.assertNotIn(private, dump)
        self.assertEqual(len(self.records("tool")), 1)

    def test_task_events_are_recorded(self):
        self.write([row("session_meta", {"id": "s"}),
                    row("event_msg", {"type": "task_started", "turn_id": "t"}),
                    row("turn_context", {"model": "test-model", "turn_id": "t"}),
                    row("event_msg", {"type": "task_complete", "turn_id": "t", "duration_ms": 123})])
        self.scan()
        self.assertEqual(len(self.records("turn")), 1)
        self.assertEqual(self.records("turn")[0]["model"], "test-model")
        self.assertEqual(self.records("activity")[0]["state"], "completed")
        self.assertEqual(self.records("duration")[0]["durationMs"], 123)

    def test_exec_rollout_is_counted_as_codex_with_a_separate_claude_parent(self):
        response = row("token_usage_record", dict(response_id="nested-response", usage=dict(input_tokens=80, cached_input_tokens=60, output_tokens=7)))
        self.write([row("session_meta", dict(id="nested", source="exec", originator="codex_exec", model_provider="openai")),
                    row("turn_context", dict(model="gpt-6.2-astra", auth_mode="chatgpt")), response, response, token_count(80)])
        self.write([claude_message()], self.claude / "projects/parent.jsonl")
        self.scan()
        rows = self.records()
        self.assertCountEqual([r["provider"] for r in rows], ["codex", "claude"])
        child = next(r for r in rows if r["provider"] == "codex")
        self.assertEqual((child["auth"], child["input"], child["cacheRead"], child["output"]), ("oauth", 80, 60, 7))

    def test_bad_lines_symlinks_and_retention(self):
        old = token_count(100)
        old["timestamp"] = "2020-01-01T00:00:00Z"
        path = self.write([old])
        with path.open("a") as stream:
            stream.write("not-json\n")
        self.write([token_count(4)], self.root / "outside.jsonl")
        (self.codex / "sessions/link.jsonl").symlink_to(self.root / "outside.jsonl")
        self.scan()
        self.assertEqual(self.records(), [])

    def test_log_symlinks_are_skipped_without_unreadable_warning(self):
        self.write([token_count(10)])
        self.write([claude_message()], self.claude / "projects/a.jsonl")
        outside = self.write([token_count(999)], self.root / "outside.jsonl")
        for directory in (self.codex / "sessions", self.claude / "projects"):
            (directory / "valid-link.jsonl").symlink_to(outside)
            (directory / "broken-link.jsonl").symlink_to(self.root / "missing.jsonl")
            loop = directory / "loop.jsonl"
            loop.symlink_to(loop)

        for _ in range(2):
            result = self.scan()
            self.assertEqual(result.warnings, set())
            self.assertTrue(result.scan_complete)
            self.assertEqual(len(self.records()), 2)
            self.assertEqual(sum(record["input"] for record in self.records()), 20)

    def test_unreadable_regular_log_still_warns_and_retries(self):
        path = self.write([token_count(10)])
        result = collector.Collector(self.db, self.codex, self.claude, ["codex"], budget=10)
        with mock.patch.object(pathlib.Path, "open", side_effect=PermissionError("unreadable fixture")):
            result.scan_file(path, "codex")
        self.assertEqual(result.warnings, {"部分日志文件无法读取, 下次刷新重试"})
        self.assertEqual(self.records(), [])

        recovered = self.scan()
        self.assertEqual(recovered.warnings, set())
        self.assertEqual(sum(record["input"] for record in self.records()), 10)

    def test_cursor_pagination_reset_and_read_only_export(self):
        self.write([token_count(10), token_count(20), token_count(30)])
        self.scan()
        first = self.db.export("", 0, 1)
        second = self.db.export(first["epoch"], first["cursor"], 1)
        self.assertTrue(first["reset"])
        self.assertTrue(first["hasMore"])
        self.assertFalse(second["reset"])
        self.assertNotEqual(first["records"][0]["id"], second["records"][0]["id"])
        stale = self.db.export(first["epoch"], 9999999, 100)
        self.assertTrue(stale["reset"])
        readonly = collector.Database(self.root / "state", writable=False)
        try:
            self.assertEqual(len(readonly.export("", 0, 100)["records"]), 3)
        finally:
            readonly.connection.close()

    def test_http_auth_and_bounded_query(self):
        server = server_module.Server(("127.0.0.1", 0), self.root / "state", b"t" * 32)
        thread = threading.Thread(target=server.serve_forever, daemon=True)
        thread.start()
        base = "http://127.0.0.1:" + str(server.server_address[1])
        try:
            with self.assertRaises(urllib.error.HTTPError) as error:
                urllib.request.urlopen(base + "/v1/changes")
            self.assertEqual(error.exception.code, 401)
            request = urllib.request.Request(base + "/v1/changes", headers={"Authorization": "Bearer " + "t" * 32})
            with urllib.request.urlopen(request) as response:
                self.assertEqual(json.load(response)["protocol"], 1)
            request = urllib.request.Request(base + "/v1/changes?limit=999999", headers={"Authorization": "Bearer " + "t" * 32})
            with self.assertRaises(urllib.error.HTTPError) as error:
                urllib.request.urlopen(request)
            self.assertEqual(error.exception.code, 400)
        finally:
            server.shutdown()
            server.server_close()
            thread.join()

    def test_claude_bridge_preserves_statusline_and_other_hooks(self):
        original = {"statusLine": {"type": "command", "command": "cat; exit 7", "padding": 3},
                    "hooks": {"Stop": [{"hooks": [{"type": "command", "command": "echo existing"}]}]},
                    "unrelated": {"setting": True}}
        settings = self.claude / "settings.json"
        settings.write_text(json.dumps(original))
        collector.configure_claude(self.claude)
        installed = json.loads(settings.read_text())
        self.assertEqual(len(installed["hooks"]["Stop"]), 2)
        collector.configure_claude(self.claude)
        self.assertEqual(json.loads(settings.read_text()), installed)
        reset = int(dt.datetime.now(dt.timezone.utc).timestamp()) + 3600
        raw = json.dumps({"session_id": "private-session", "cwd": "/private/project",
                          "rate_limits": {"five_hour": {"used_percentage": 23, "resets_at": reset}},
                          "access_token": "SECRET_CREDENTIAL"}).encode()
        result = subprocess.run(installed["statusLine"]["command"], shell=True, input=raw, capture_output=True)
        self.assertEqual(result.stdout, raw)
        self.assertEqual(result.returncode, 7)
        signals = next((self.claude / "codexbar-usage/signals").glob("*.jsonl")).read_text()
        self.assertNotIn("SECRET_CREDENTIAL", signals)
        self.assertNotIn("private-session", signals)
        self.scan()
        quotas = json.loads(self.db.get("quotas"))
        self.assertEqual(quotas[0]["windows"][0]["usedPercent"], 23)
        self.assertEqual(quotas[0]["windows"][0]["resetsAt"], reset)
        collector.configure_claude(self.claude, uninstall=True)
        self.assertEqual(json.loads(settings.read_text()), original)

    def test_claude_refresh_interval_is_specific_to_this_installation(self):
        settings = self.claude / "settings.json"
        original = {"statusLine": {"type": "command", "command": "cat", "padding": 3}}
        settings.write_text(json.dumps(original))
        collector.configure_claude(self.claude, include_hooks=False)
        journal = self.claude / "codexbar-usage/installation.json"
        state = json.loads(journal.read_text())
        self.assertNotIn("refreshInterval", state["installedStatusLine"])
        state["installedStatusLine"]["refreshInterval"] = 30
        journal.write_text(json.dumps(state))
        settings.write_text(json.dumps({"statusLine": state["installedStatusLine"]}))
        collector.configure_claude(self.claude, include_hooks=False)
        self.assertEqual(json.loads(settings.read_text())["statusLine"]["refreshInterval"], 30)
        collector.configure_claude(self.claude, uninstall=True)
        self.assertEqual(json.loads(settings.read_text()), original)

    def test_bridge_refuses_to_overwrite_later_user_edits(self):
        settings = self.claude / "settings.json"
        collector.configure_claude(self.claude)
        changed = json.loads(settings.read_text())
        changed["statusLine"]["command"] = "echo new-user-command"
        settings.write_text(json.dumps(changed))
        with self.assertRaises(ValueError):
            collector.configure_claude(self.claude, uninstall=True)
        self.assertEqual(json.loads(settings.read_text()), changed)

    def test_bridge_recovers_interrupted_installation(self):
        original = {"statusLine": {"type": "command", "command": "cat"}}
        settings = self.claude / "settings.json"
        settings.write_text(json.dumps(original))
        write = collector.atomic_write

        def fail_settings(path, data):
            if path == settings:
                raise OSError("模拟中断")
            write(path, data)

        with mock.patch.object(collector, "atomic_write", side_effect=fail_settings):
            with self.assertRaises(OSError):
                collector.configure_claude(self.claude)
        self.assertEqual(json.loads(settings.read_text()), original)
        collector.configure_claude(self.claude)
        collector.configure_claude(self.claude, uninstall=True)
        self.assertEqual(json.loads(settings.read_text()), original)

    def test_bridge_reinstall_updates_script_without_duplicate_hooks(self):
        collector.configure_claude(self.claude)
        script = self.claude / "codexbar-usage/collector.py"
        script.write_text("old script")
        collector.configure_claude(self.claude)
        self.assertIn("def capture_claude", script.read_text())
        settings = json.loads((self.claude / "settings.json").read_text())
        self.assertEqual(len(settings["hooks"]["Stop"]), 1)

    def test_unknown_database_schema_is_rejected(self):
        self.db.connection.execute("PRAGMA user_version=2")
        self.db.connection.commit()
        with self.assertRaises(ValueError):
            collector.Database(self.root / "state")
        with self.assertRaises(ValueError):
            collector.Database(self.root / "state", writable=False)

    def test_oversized_statusline_input_still_reaches_original_command(self):
        settings = self.claude / "settings.json"
        settings.write_text(json.dumps({"statusLine": {"type": "command", "command": "cat"}}))
        collector.configure_claude(self.claude)
        command = json.loads(settings.read_text())["statusLine"]["command"]
        raw = b"x" * (collector.MAX_LINE + 1024)
        result = subprocess.run(command, shell=True, input=raw, capture_output=True)
        self.assertEqual(result.stdout, raw)
        self.assertEqual(result.returncode, 0)

    def test_quiet_collection_updates_database_without_exporting_payload(self):
        self.write([token_count(17)])
        command = [sys.executable, str(ROOT / "CodexBar/Resources/UsageCollector.py"), "collect", "--quiet",
                   "--state-dir", str(self.root / "state"), "--codex-home", str(self.codex),
                   "--claude-home", str(self.claude), "--providers", "codex"]
        result = subprocess.run(command, capture_output=True, check=True)
        self.assertEqual(result.stdout, b"")
        self.assertEqual(result.stderr, b"")
        self.assertEqual(sum(r["input"] for r in self.records()), 17)


if __name__ == "__main__":
    unittest.main()

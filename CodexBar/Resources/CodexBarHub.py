#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""CodexBar 多节点汇聚中枢服务, 读写密钥分离并强制防重放签名校验"""

import argparse
import base64
import gzip
import hashlib
import hmac
import http.server
import json
import math
import os
import pathlib
import re
import secrets
import signal
import socketserver
import sqlite3
import sys
import threading
import time
import urllib.parse
import uuid
import zlib

HUB_PROTOCOL = 2
RETENTION_DAYS = 210
MAX_BODY_BYTES = 512 * 1024
VALID_PROVIDERS = ("codex", "claude", "gemini")
COUNTERS = ("input", "output", "cacheRead", "cacheWrite", "reasoning", "turns",
            "tools", "permissions", "compactions", "subagents", "durationMs")


def encode_json(value):
    return json.dumps(value, ensure_ascii=False, separators=(",", ":"), allow_nan=False)


def hash_read_token(raw_token):
    return hashlib.sha256(("codexbar-hub-read-v1:" + raw_token.strip()).encode()).hexdigest()


def derive_signing_key(raw_token):
    return hashlib.sha256(("codexbar-probe-v1:" + raw_token.strip()).encode()).hexdigest()


def expected_signature(signing_key, node_id, ts_str, nonce, body_bytes):
    body_hash = hashlib.sha256(body_bytes).hexdigest()
    msg = f"{node_id}\n{ts_str}\n{nonce}\n{body_hash}".encode()
    return hmac.new(signing_key.encode(), msg, hashlib.sha256).hexdigest()


def sanitize_text(value, limit=120):
    if not isinstance(value, str):
        return ""
    return "".join(ch for ch in value if ch.isprintable())[:limit]


def account_key(value):
    return value if isinstance(value, str) and re.fullmatch(r"[0-9a-f]{64}", value) else None


def valid_usage_window(win):
    if not isinstance(win, dict) or not isinstance(win.get("decreased"), bool):
        return False
    for key in ("resetsAt", "firstAt", "lastAt", "firstUsed", "lastUsed", "maxUsed"):
        v = win.get(key)
        if type(v) not in (int, float) or not math.isfinite(v) or v < 0 or (key.endswith("Used") and v > 100):
            return False
    points = win.get("observations")
    return isinstance(points, list) and all(
        isinstance(p, dict) and type(p.get("at")) in (int, float) and math.isfinite(p["at"]) and p["at"] > 0
        and type(p.get("used")) in (int, float) and 0 <= p["used"] <= 100 for p in points)


# 单次授权只允许回传固定的订阅历史, 与日常上报的游标和实时任务分开
HISTORY_BLOCK = 256 * 1024
HISTORY_LIMIT = 96


def valid_codex_history(data, account):
    if not isinstance(data, dict) or set(data) != {"quota", "tokens"}:
        return False
    q, t = data["quota"], data["tokens"]
    common = {"schema", "accountKey", "generatedAt", "scannedAt", "complete", "ready"}
    now = time.time()
    for item in (q, t):
        if (not isinstance(item, dict) or item.get("schema") != 1 or item.get("accountKey") != account
                or item.get("ready") is not True or item.get("complete") is not True
                or type(item.get("scannedAt")) not in (float, int) or type(item.get("generatedAt")) not in (float, int)
                or not 0 < item["scannedAt"] <= item["generatedAt"] <= now + 60):
            return False
    if set(q) != common | {"windows", "plans"} or set(t) != common | {
            "records", "truncated", "requestContextVersion", "unattributedDays", "unattributedCount"}:
        return False
    if (not isinstance(q["windows"], list) or len(q["windows"]) > 1000
            or not isinstance(q["plans"], list) or len(q["plans"]) > 1000
            or not isinstance(t["records"], list) or len(t["records"]) > 60000
            or type(t["truncated"]) is not bool or t["requestContextVersion"] != 2):
        return False
    points = 0
    for w in q["windows"]:
        if not valid_usage_window(w) or set(w) != {"resetsAt", "firstAt", "firstUsed", "lastAt", "lastUsed", "maxUsed",
                                                 "decreased", "observations"}:
            return False
        points += len(w["observations"])
        if (points > 100000 or not w["observations"] or any(set(p) != {"at", "used"} or p["at"] > now + 60
                or not -60 <= w["resetsAt"] - p["at"] <= 8 * 86400 for p in w["observations"])):
            return False
    for plan in q["plans"]:
        if (not isinstance(plan, dict) or set(plan) != {"at", "resetsAt", "plan"}
                or type(plan["at"]) not in (int, float) or not 0 < plan["at"] <= now + 60
                or type(plan["resetsAt"]) not in (int, float) or not 0 < plan["resetsAt"] <= now + 8 * 86400
                or not isinstance(plan["plan"], str) or len(plan["plan"]) > 64):
            return False
    days = t["unattributedDays"]
    if (not isinstance(days, dict) or len(days) > 72 or type(t["unattributedCount"]) is not int
            or any(not k.isdecimal() or len(k) > 8 or type(n) is not int or not 0 <= n <= 10**9 for k, n in days.items())
            or sum(days.values()) != t["unattributedCount"]):
        return False
    for row in t["records"]:
        if (not isinstance(row, dict) or set(row) - {"id", "at", "tokens", "model", "speed", "requestInputTokens"}
                or not account_key(row.get("id")) or type(row.get("at")) not in (float, int)
                or not 0 < row["at"] <= t["generatedAt"] + 60
                or not isinstance(row.get("model"), str) or not 0 < len(row["model"]) <= 120
                or row.get("speed") is not None and (not isinstance(row["speed"], str) or len(row["speed"]) > 40)):
            return False
        tokens = row.get("tokens")
        if (not isinstance(tokens, dict) or set(tokens) != {"input", "cached", "output"}
                or any(type(n) is not int or not 0 <= n <= 10**15 for n in tokens.values())
                or "requestInputTokens" in row and (type(row["requestInputTokens"]) is not int
                    or row["requestInputTokens"] != tokens["input"] + tokens["cached"])):
            return False
    return True


def history_block(raw):
    stream = zlib.decompressobj()
    data = stream.decompress(raw, HISTORY_BLOCK + 1)
    if not stream.eof or stream.unused_data or not 0 < len(data) <= HISTORY_BLOCK:
        raise ValueError("订阅历史分块无效")
    return data


def valid_record(rec):
    if not isinstance(rec, dict):
        return False
    if any(not isinstance(rec.get(k), str) or not re.fullmatch(r"[0-9a-f]{64}", rec[k]) for k in ("id", "session")):
        return False
    if rec.get("provider") not in VALID_PROVIDERS or rec.get("auth") not in ("unknown", "oauth", "api"):
        return False
    if "subscriptionEligible" in rec and type(rec["subscriptionEligible"]) is not bool:
        return False
    if "speed" in rec and (rec.get("kind") != "usage" or rec["speed"] not in ("standard", "fast", "ultrafast")):
        return False
    if not isinstance(rec.get("day"), str) or not re.fullmatch(r"20[0-9]{2}-[01][0-9]-[0-3][0-9]", rec["day"]):
        return False
    if any(not isinstance(rec.get(k), str) or len(rec[k]) > lim for k, lim in (("model", 120), ("project", 120), ("kind", 30), ("state", 30))):
        return False
    at = rec.get("observedAt")
    if isinstance(at, bool) or not isinstance(at, (int, float)) or not math.isfinite(at) or not (0 < at < time.time() + 86400):
        return False
    for key in COUNTERS:
        val = rec.get(key)
        if type(val) is not int or not (0 <= val <= 10 ** 12):
            return False
    if "cacheWrite1h" in rec:
        cw1h = rec["cacheWrite1h"]
        if type(cw1h) is not int or not (0 <= cw1h <= rec["cacheWrite"]):
            return False
    if "requestInputTokens" in rec:
        req_in = rec["requestInputTokens"]
        if type(req_in) is not int or req_in != rec["input"]:
            return False
    return True


def valid_quota(quota):
    if not isinstance(quota, dict) or quota.get("provider") not in VALID_PROVIDERS:
        return False
    at = quota.get("observedAt")
    if isinstance(at, bool) or not isinstance(at, (int, float)) or not math.isfinite(at) or at <= 0:
        return False
    windows = quota.get("windows")
    if not isinstance(windows, list) or len(windows) > 10:
        return False
    for win in windows:
        if not isinstance(win, dict) or not isinstance(win.get("name"), str) or len(win["name"]) > 40:
            return False
        used = win.get("usedPercent")
        if isinstance(used, bool) or not isinstance(used, (int, float)) or not math.isfinite(used) or not (0 <= used <= 100):
            return False
        when = win.get("observedAt", at)
        if type(when) not in (float, int) or not 0 < when <= at:
            return False
        rst = win.get("resetsAt")
        if rst is not None and (isinstance(rst, bool) or not isinstance(rst, (int, float)) or not math.isfinite(rst) or rst <= 0):
            return False
    return True


def claude_display(value, now):
    result = {}
    for key, duration in (("five_hour", 18000), ("seven_day", 604800)):
        window = value.get(key)
        if not isinstance(window, dict):
            continue
        at, reset, used = window.get("observed_at"), window.get("resets_at"), window.get("used_percentage")
        if (type(at) is int and type(reset) is int and 0 < at <= now and at < reset <= at + duration + 60
                and type(used) in (int, float) and 0 <= used <= 100 and (key == "five_hour" or reset > now)):
            result[key] = {"observed_at": at, "resets_at": reset, "used_percentage": used}
    cut = value.get("cleared_at")
    if type(cut) is int and now - 604800 < cut <= result.get("seven_day", {}).get("observed_at", 0):
        result["cleared_at"] = cut
    return result


def merge_claude_displays(samples, cut=0):
    cut = max([cut] + [s.get("cleared_at", 0) for s in samples])
    result = {}
    for name in ("five_hour", "seven_day"):
        candidates = [s[name] for s in samples if name in s and s[name]["observed_at"] >= cut]
        if candidates:
            result[name] = max(candidates, key=lambda w: (w["resets_at"], w["used_percentage"], -w["observed_at"]))
    if cut and "seven_day" in result:
        result["cleared_at"] = cut
    return result


def valid_live_task(task):
    if not isinstance(task, dict):
        return False
    if not isinstance(task.get("id"), str) or not re.fullmatch(r"[0-9a-f]{64}", task["id"]):
        return False
    if task.get("provider") not in VALID_PROVIDERS:
        return False
    if "fastMode" in task and not isinstance(task["fastMode"], bool):
        return False
    if task.get("state") not in ("running", "waiting", "completed", "ended", "unknown"):
        return False
    if not isinstance(task.get("project"), str) or len(task["project"]) > 100:
        return False
    started = task.get("startedAt")
    updated = task.get("updatedAt")
    if any(isinstance(v, bool) or not isinstance(v, (int, float)) or not math.isfinite(v) or v <= 0 for v in (started, updated)):
        return False
    if updated < started:
        return False
    return True


def build_bundled_probe_script():
    here = pathlib.Path(__file__).resolve().parent
    if not (here / "CodexBarProbe.py").is_file():
        here = here.parent / "CodexBar/Resources"
    header = "#!/usr/bin/env python3\n# -*- coding: utf-8 -*-\nimport base64\n"
    for module, filename in (("EMBEDDED_USAGE_COLLECTOR", "UsageCollector.py"), ("EMBEDDED_SHARED_CODEX", "SharedCodexCollector.py")):
        encoded = base64.encodebytes((here / filename).read_bytes()).decode("ascii")
        header += module + ' = base64.b64decode("""\n' + encoded + '""").decode("utf-8")\n'
    probe_src = (here / "CodexBarProbe.py").read_text(encoding="utf-8")
    stripped_probe = "\n".join(
        line for line in probe_src.splitlines()
        if not line.startswith("#!") and "coding: utf-8" not in line
    )
    return (header + stripped_probe + "\n").encode("utf-8")


INSTALL_SH_TEMPLATE = """#!/bin/sh
# codexbar-installer-feature: additional-dirs
set -eu

HUB_URL=""
read_hub_url() {
    while [ "$#" -gt 0 ]; do
        case "$1" in
            --hub) HUB_URL="$2"; shift 2 ;;
            --node|--providers|--additional-dirs|--config|--state-dir|--codex-home|--claude-home|--gemini-home) shift 2 ;;
            --pure-readonly|--no-service) shift ;;
            *) echo "CodexBar: 安装选项无效" >&2; return 1 ;;
        esac
    done
}
read_hub_url "$@"

if [ -z "$HUB_URL" ]; then
    echo "CodexBar: 缺少 --hub 参数" >&2
    exit 1
fi

if [ -z "${CODEXBAR_TOKEN:-}" ]; then
    echo "CodexBar: 请通过 CODEXBAR_TOKEN 环境变量提供节点密钥" >&2
    exit 1
fi

PYTHON_BIN=""
for candidate in python3 /opt/homebrew/bin/python3 /usr/local/bin/python3 /usr/bin/python3; do
    if command -v "$candidate" >/dev/null 2>&1; then
        PYTHON_BIN="$(command -v "$candidate")"
        break
    fi
done

if [ -z "$PYTHON_BIN" ]; then
    echo "CodexBar: 需要安装 Python 3.9 或更高版本" >&2
    exit 1
fi

SHARE_DIR="${XDG_DATA_HOME:-$HOME/.local/share}/codexbar-probe"
mkdir -p "$SHARE_DIR"
chmod 700 "$SHARE_DIR"
TMP_SCRIPT="$(mktemp "$SHARE_DIR/.probe-install.XXXXXXXX")"
trap 'rm -f "$TMP_SCRIPT"' EXIT
curl --noproxy '*' -fsSL "${HUB_URL%/}/probe.py" -o "$TMP_SCRIPT" 2>/dev/null || curl -fsSL "${HUB_URL%/}/probe.py" -o "$TMP_SCRIPT"
"$PYTHON_BIN" "$TMP_SCRIPT" install "$@"
"""


class HubStore:
    def __init__(self, directory, read_token_hash=None):
        self.directory = pathlib.Path(directory)
        self.directory.mkdir(parents=True, exist_ok=True, mode=0o700)
        self.db_path = self.directory / "hub-v1.sqlite"
        self.lock = threading.RLock()
        self.histories = {}
        self.claude_targets = set()
        self.claude_display = {}
        self.claude_peers = {}
        self.condition = threading.Condition(self.lock)
        self.nonces = {}
        self.auth_failures = {}
        self.conn = sqlite3.connect(str(self.db_path), timeout=5, check_same_thread=False)
        self.conn.execute("PRAGMA foreign_keys=ON")
        self.conn.execute("PRAGMA journal_mode=WAL")
        self.conn.executescript("""
            PRAGMA user_version=1;
            CREATE TABLE IF NOT EXISTS meta(key TEXT PRIMARY KEY, value TEXT NOT NULL);
            CREATE TABLE IF NOT EXISTS nodes(
                id TEXT PRIMARY KEY,
                name TEXT NOT NULL,
                signing_key TEXT NOT NULL,
                enabled INTEGER NOT NULL DEFAULT 1,
                providers TEXT NOT NULL DEFAULT 'codex,claude,gemini',
                bridge_statusline INTEGER NOT NULL DEFAULT 1,
                detected_providers TEXT NOT NULL DEFAULT '[]',
                probe_version TEXT NOT NULL DEFAULT '',
                platform TEXT NOT NULL DEFAULT '',
                last_seen REAL NOT NULL DEFAULT 0,
                warnings TEXT NOT NULL DEFAULT '[]',
                quotas TEXT NOT NULL DEFAULT '[]',
                gemini_plan TEXT NOT NULL DEFAULT '',
                codex_auth TEXT NOT NULL DEFAULT 'unknown'
            );
            CREATE TABLE IF NOT EXISTS records(
                node TEXT NOT NULL,
                id TEXT NOT NULL,
                day TEXT NOT NULL,
                revision INTEGER NOT NULL,
                payload TEXT NOT NULL,
                PRIMARY KEY(node, id)
            );
            CREATE INDEX IF NOT EXISTS hub_records_rev ON records(revision);
            CREATE INDEX IF NOT EXISTS hub_records_day ON records(day);
            CREATE TABLE IF NOT EXISTS live_tasks(
                node TEXT NOT NULL,
                id TEXT NOT NULL,
                updated REAL NOT NULL,
                payload TEXT NOT NULL,
                PRIMARY KEY(node, id)
            );
            CREATE TABLE IF NOT EXISTS gemini_val_usage(
                node TEXT NOT NULL,
                id TEXT NOT NULL,
                at REAL NOT NULL,
                payload TEXT NOT NULL,
                PRIMARY KEY(node, id)
            );
            CREATE TABLE IF NOT EXISTS gemini_val_windows(
                node TEXT NOT NULL,
                reset REAL NOT NULL,
                payload TEXT NOT NULL,
                PRIMARY KEY(node, reset)
            );
            CREATE TABLE IF NOT EXISTS gemini_node_scope(
                node TEXT PRIMARY KEY REFERENCES nodes(id) ON DELETE CASCADE,
                account TEXT NOT NULL, observed REAL NOT NULL, evidence TEXT NOT NULL);
            CREATE TABLE IF NOT EXISTS gemini_usage_accounts(
                node TEXT NOT NULL, id TEXT NOT NULL, account TEXT NOT NULL, at REAL NOT NULL,
                PRIMARY KEY(node,id), FOREIGN KEY(node,id) REFERENCES records(node,id) ON DELETE CASCADE);
            CREATE INDEX IF NOT EXISTS gemini_usage_by_account ON gemini_usage_accounts(account,at);
            CREATE TABLE IF NOT EXISTS claude_val_windows(
                node TEXT NOT NULL,
                reset REAL NOT NULL,
                payload TEXT NOT NULL,
                PRIMARY KEY(node, reset)
            );
        """)
        self.conn.execute("INSERT OR IGNORE INTO meta VALUES('epoch', ?)", (str(uuid.uuid4()),))
        self.conn.execute("INSERT OR IGNORE INTO meta VALUES('revision', '0')")
        self.conn.execute("INSERT OR IGNORE INTO meta VALUES('liveRevision', '0')")
        if read_token_hash:
            self.conn.execute("INSERT OR REPLACE INTO meta VALUES('readTokenHash', ?)", (read_token_hash,))
        self.conn.commit()
        os.chmod(self.db_path, 0o600)

    def close(self):
        with self.lock:
            self.conn.close()

    def get_meta(self, key, default=""):
        row = self.conn.execute("SELECT value FROM meta WHERE key=?", (key,)).fetchone()
        return row[0] if row else default

    def set_meta(self, key, value):
        self.conn.execute("INSERT OR REPLACE INTO meta VALUES(?, ?)", (key, str(value)))

    def allow_attempt(self, client_ip):
        now = time.monotonic()
        with self.lock:
            history = [t for t in self.auth_failures.get(client_ip, []) if now - t < 60]
            if not history:
                self.auth_failures.pop(client_ip, None)
            else:
                self.auth_failures[client_ip] = history
            return len(history) < 12

    def record_auth_failure(self, client_ip):
        now = time.monotonic()
        with self.lock:
            history = [t for t in self.auth_failures.get(client_ip, []) if now - t < 60]
            history.append(now)
            self.auth_failures[client_ip] = history[:20]

    def verify_read_token(self, authorization_header):
        if not isinstance(authorization_header, str) or not authorization_header.startswith("Bearer "):
            return False
        raw = authorization_header[7:].strip()
        if len(raw) < 24 or len(raw) > 512:
            return False
        candidate = hash_read_token(raw)
        with self.lock:
            expected = self.get_meta("readTokenHash", "")
        return bool(expected) and hmac.compare_digest(candidate, expected)

    def verify_node_push(self, node_id, ts_str, nonce, signature, body_bytes):
        if not re.fullmatch(r"[A-Za-z0-9_.-]{1,80}", node_id or ""):
            return None
        if not re.fullmatch(r"[0-9]{9,12}", ts_str or "") or not re.fullmatch(r"[0-9a-f]{16,64}", nonce or ""):
            return None
        if not re.fullmatch(r"[0-9a-f]{64}", signature or ""):
            return None
        now = time.time()
        ts = int(ts_str)
        if abs(now - ts) > 300:
            return None
        with self.lock:
            row = self.conn.execute(
                "SELECT id, name, signing_key, enabled, providers, bridge_statusline FROM nodes WHERE id=?",
                (node_id,)
            ).fetchone()
            if not row:
                return None
            expected = expected_signature(row[2], node_id, ts_str, nonce, body_bytes)
            if not hmac.compare_digest(signature, expected):
                return None
            # 清理超期 Nonce 并拒绝窗口内重放请求
            expired = [k for k, exp in self.nonces.items() if exp < now]
            for k in expired:
                self.nonces.pop(k, None)
            nonce_key = f"{node_id}:{nonce}"
            if nonce_key in self.nonces or len(self.nonces) > 20000:
                return None
            self.nonces[nonce_key] = now + 620
            return {
                "id": row[0],
                "name": row[1],
                "enabled": bool(row[3]),
                "providers": [p for p in row[4].split(",") if p in VALID_PROVIDERS],
                "bridgeStatusLine": bool(row[5])
            }

    def upsert_node(self, payload):
        node_id = str(payload.get("id") or "").strip()
        name = sanitize_text(payload.get("name") or node_id, 80)
        if not re.fullmatch(r"[A-Za-z0-9_.-]{1,80}", node_id) or not name:
            raise ValueError("节点标识或名称格式无效")
        providers_raw = payload.get("enabledProviders")
        if isinstance(providers_raw, list):
            providers = [p for p in providers_raw if p in VALID_PROVIDERS]
        else:
            providers = list(VALID_PROVIDERS)
        enabled = 1 if payload.get("enabled", True) else 0
        bridge = 1 if payload.get("bridgeStatusLine", True) else 0
        signing_key = str(payload.get("signingKey") or "").strip()
        with self.lock:
            existing = self.conn.execute("SELECT signing_key FROM nodes WHERE id=?", (node_id,)).fetchone()
            if signing_key:
                if not re.fullmatch(r"[0-9a-f]{64}", signing_key):
                    raise ValueError("签名密钥摘要无效")
            elif existing:
                signing_key = existing[0]
            else:
                raise ValueError("新建节点必须提供签名密钥摘要")
            self.conn.execute("""
                INSERT INTO nodes(id, name, signing_key, enabled, providers, bridge_statusline)
                VALUES(?, ?, ?, ?, ?, ?)
                ON CONFLICT(id) DO UPDATE SET
                    name=excluded.name,
                    signing_key=excluded.signing_key,
                    enabled=excluded.enabled,
                    providers=excluded.providers,
                    bridge_statusline=excluded.bridge_statusline
            """, (node_id, name, signing_key, enabled, ",".join(providers), bridge))
            allowed = set(providers) if enabled else set()
            if "codex" not in allowed or not existing or existing[0] != signing_key:
                self.histories.pop(node_id, None)
            if "claude" not in allowed or not existing or existing[0] != signing_key:
                self.revoke_claude_display(node_id)
            for tid, raw in self.conn.execute("SELECT id,payload FROM live_tasks WHERE node=?", (node_id,)).fetchall():
                if json.loads(raw).get("provider") not in allowed:
                    self.conn.execute("DELETE FROM live_tasks WHERE node=? AND id=?", (node_id, tid))
            stored = self.conn.execute("SELECT quotas FROM nodes WHERE id=?", (node_id,)).fetchone()
            quotas = [q for q in json.loads(stored[0] or "[]") if q.get("provider") in allowed]
            self.conn.execute("UPDATE nodes SET quotas=? WHERE id=?", (encode_json(quotas), node_id))
            live_rev = int(self.get_meta("liveRevision", "0")) + 1
            self.set_meta("liveRevision", live_rev)
            self.conn.commit()
            self.condition.notify_all()
            return self._nodes_list_locked()

    def revoke_claude_display(self, node_id):
        self.claude_peers.pop(node_id, None)
        self.claude_targets.discard(node_id)

    def delete_node(self, node_id):
        with self.lock:
            self.histories.pop(node_id, None)
            self.revoke_claude_display(node_id)
            self.conn.execute("DELETE FROM records WHERE node=?", (node_id,))
            self.conn.execute("DELETE FROM live_tasks WHERE node=?", (node_id,))
            self.conn.execute("DELETE FROM gemini_val_usage WHERE node=?", (node_id,))
            self.conn.execute("DELETE FROM gemini_val_windows WHERE node=?", (node_id,))
            self.conn.execute("DELETE FROM claude_val_windows WHERE node=?", (node_id,))
            self.conn.execute("DELETE FROM nodes WHERE id=?", (node_id,))
            rev = int(self.get_meta("revision", "0")) + 1
            live_rev = int(self.get_meta("liveRevision", "0")) + 1
            self.set_meta("revision", rev)
            self.set_meta("liveRevision", live_rev)
            self.conn.commit()
            self.condition.notify_all()

    def publish_claude_display(self, payload):
        targets = payload.get("targets")
        if (not isinstance(targets, list) or len(targets) > 256 or
                not all(isinstance(t, str) and re.fullmatch(r"[A-Za-z0-9_.-]{1,80}", t) for t in targets)):
            raise ValueError("额度接收节点无效")
        with self.lock:
            allowed = {node for node, providers in self.conn.execute("SELECT id,providers FROM nodes WHERE enabled=1")
                       if "claude" in providers.split(",")}
            # 只有管理端明确选中的 Claude 节点能收到汇总, 不给探针任何查询权限
            self.claude_targets = allowed.intersection(targets)
            self.claude_peers = {k: v for k, v in self.claude_peers.items() if k in self.claude_targets}
            self.claude_display = claude_display(payload, time.time())

    def exchange_claude_display(self, node, incoming, now):
        if not isinstance(incoming, dict) or node not in self.claude_targets:
            self.claude_peers.pop(node, None)
            return {}
        previous = claude_display(self.claude_peers.get(node, {}), now)
        local = merge_claude_displays([previous, claude_display(incoming, now)])
        self.claude_peers[node] = local
        # Mac 休眠时仍允许已授权的节点互通, 无需把对端记录存入账本
        samples = [claude_display(self.claude_display, now)]
        samples.extend(claude_display(v, now) for k, v in self.claude_peers.items() if k != node)
        return merge_claude_displays(samples, local.get("cleared_at", 0))

    def request_codex_history(self, payload):
        node = payload.get("nodeID")
        account = account_key(payload.get("accountKey"))
        if not account or not isinstance(node, str) or not re.fullmatch(r"[A-Za-z0-9_.-]{1,80}", node):
            raise ValueError("订阅历史请求无效")
        with self.lock:
            row = self.conn.execute("SELECT enabled,providers,last_seen FROM nodes WHERE id=?", (node,)).fetchone()
            if not row or not row[0] or "codex" not in row[1].split(","):
                return {"status": "disabled"}
            if time.time() - row[2] > 120:
                return {"status": "offline"}
            job = self.histories.get(node)
            if "request" in payload:
                if not job or job["account"] != account or job["id"] != payload["request"]:
                    return {"status": "expired"}
                if job["status"] == "ready":
                    # 一次请求只交付完整快照, 分块只在内存中用于下一次增量传输
                    result = job.pop("result", None)
                    if result is not None:
                        return result
                    return {"status": "expired"}
                return {"status": job["status"], "request": job["id"]}
            blocks = job["blocks"] if job and job["account"] == account else {}
            job = {"account": account, "id": uuid.uuid4().hex, "status": "pending",
                   "started": time.monotonic(), "blocks": blocks, "incoming": {}}
            self.histories[node] = job
            return {"status": "pending", "request": job["id"]}

    def accept_codex_history(self, node_info, part):
        if not isinstance(part, dict):
            raise ValueError("订阅历史无效")
        node = node_info["id"]
        with self.lock:
            job = self.histories.get(node)
            if (not job or job["status"] != "pending" or job["id"] != part.get("request")
                    or time.monotonic() - job["started"] > 180):
                return {"ok": False}
            if part.get("error") in ("unavailable", "incomplete"):
                job["status"] = part["error"]
                job["incoming"].clear()
                return {"ok": True}
            if part.get("accountKey") != job["account"]:
                job.update(status="mismatch", blocks={}, incoming={})
                return {"ok": False}
            if part.get("begin") is True:
                return {"ok": True, "known": list(job["blocks"])}
            if "block" in part:
                if not isinstance(part["block"], str) or len(job["incoming"]) >= HISTORY_LIMIT:
                    raise ValueError("订阅历史分块超限")
                blob = base64.b64decode(part["block"], validate=True)
                digest = hashlib.sha256(history_block(blob)).hexdigest()
                job["incoming"][digest] = blob
                return {"ok": True}
            order = part.get("order")
            if (not isinstance(order, list) or not 1 <= len(order) <= HISTORY_LIMIT
                    or not all(account_key(key) for key in order)):
                raise ValueError("订阅历史清单无效")
            known = {**job["blocks"], **job["incoming"]}
            if not all(key in known for key in order):
                raise ValueError("订阅历史分块不全")
            blocks = {key: known[key] for key in order}
        # 大快照解码和验证不占用节点上报锁
        raw = b"".join(history_block(blocks[key]) for key in order)
        data = json.loads(raw)
        if not valid_codex_history(data, job["account"]):
            raise ValueError("订阅历史字段无效")
        result = gzip.compress(encode_json({"status": "ready", **data}).encode(), compresslevel=1)
        with self.lock:
            if self.histories.get(node) is not job or job["status"] != "pending":
                return {"ok": False}
            job.update(status="ready", result=result, blocks=blocks, incoming={})
        return {"ok": True}

    def ingest_push(self, node_info, payload):
        node_id = node_info["id"]
        records = payload.get("records")
        quotas = payload.get("quotas")
        live_tasks = payload.get("liveTasks")
        warnings = payload.get("warnings")
        detected = payload.get("detectedProviders")
        if not isinstance(records, list) or len(records) > 1000 or not all(valid_record(r) for r in records):
            raise ValueError("记录批次校验失败")
        if not isinstance(quotas, list) or len(quotas) > 6 or not all(valid_quota(q) for q in quotas):
            raise ValueError("额度快照校验失败")
        if not isinstance(live_tasks, list) or len(live_tasks) > 200 or not all(valid_live_task(t) for t in live_tasks):
            raise ValueError("实时任务校验失败")
        if not isinstance(warnings, list) or len(warnings) > 30:
            warnings = []
        clean_warnings = [sanitize_text(w, 300) for w in warnings if isinstance(w, str)]
        clean_detected = [p for p in (detected if isinstance(detected, list) else []) if p in VALID_PROVIDERS]
        probe_ver = sanitize_text(payload.get("probeVersion") or "", 40)
        plat = sanitize_text(payload.get("platform") or "", 80)
        gemini_plan = sanitize_text(payload.get("geminiPlan") or "", 40)
        codex_auth = payload.get("currentCodexAuthentication")
        if codex_auth not in ("unknown", "oauth", "api"):
            codex_auth = None
        now = time.time()
        cutoff_day = time.strftime("%Y-%m-%d", time.gmtime(now - RETENTION_DAYS * 86400))

        with self.lock:
            self.conn.execute("BEGIN IMMEDIATE")
            try:
                # 验签与入库之间管理员可能已停用或移除节点, 写事务内以当前配置为准
                prev_node = self.conn.execute("SELECT quotas,enabled,providers,bridge_statusline,codex_auth FROM nodes WHERE id=?", (node_id,)).fetchone()
                if not prev_node:
                    raise ValueError("节点已移除")
                allowed = [p for p in prev_node[2].split(",") if p in VALID_PROVIDERS] if prev_node[1] else []
                reply = {"ok": True, "desiredProviders": allowed, "bridgeStatusLine": bool(prev_node[3])}
                for key, job in list(self.histories.items()):
                    if time.monotonic() - job["started"] > 3600:
                        self.histories.pop(key, None)
                job = self.histories.get(node_id)
                if "codex" in allowed and job and job["status"] == "pending" and time.monotonic() - job["started"] < 180:
                    reply["codexHistoryRequest"] = job["id"]
                if not allowed:
                    self.conn.execute("UPDATE nodes SET last_seen=? WHERE id=?", (now, node_id))
                    self.conn.commit()
                    return reply
                records = [r for r in records if r["provider"] in allowed]
                quotas = [q for q in quotas if q["provider"] in allowed]
                live_tasks = [t for t in live_tasks if t["provider"] in allowed]
                old_quotas_json = prev_node[0]
                scope_changed = False
                new_quotas_json = encode_json(quotas)
                rev = int(self.get_meta("revision", "0"))
                if payload.get("reset") is True:
                    self.conn.executemany("DELETE FROM records WHERE node=? AND payload LIKE ?",
                                          [(node_id, '%"provider":"' + provider + '"%') for provider in allowed])
                    rev += 1
                for rec in records:
                    existing = self.conn.execute("SELECT payload FROM records WHERE node=? AND id=?", (node_id, rec["id"])).fetchone()
                    prev = json.loads(existing[0]) if existing else None
                    if prev and rec["kind"] == "activity" and rec["observedAt"] < prev["observedAt"]:
                        continue
                    has_role = "subscriptionEligible" in rec
                    if prev and has_role:
                        # 来源端已按请求 ID 对账, 改正目录归属时不沿用另一目录的金额依据
                        if rec["subscriptionEligible"] != prev.get("subscriptionEligible", True):
                            prev = None
                    elif prev and "subscriptionEligible" in prev:
                        rec["subscriptionEligible"] = prev["subscriptionEligible"]
                    if rec.get("subscriptionEligible") is False:
                        rec.pop("accountKey", None)
                    if prev:
                        if rec["provider"] == "codex" and not has_role:
                            if rec["auth"] == "unknown" and (rec["kind"] != "activity" or rec["observedAt"] == prev["observedAt"]):
                                rec["auth"] = prev["auth"]
                        if ("geminiAccountKey" not in payload and rec["provider"] == "gemini"
                                and rec.get("subscriptionEligible", True) and account_key(prev.get("accountKey"))):
                            rec.setdefault("accountKey", prev["accountKey"])
                        for k in COUNTERS:
                            rec[k] = max(rec[k], prev.get(k, 0))
                        if "speed" in prev and "speed" not in rec:
                            rec["speed"] = prev["speed"]
                        has_cw1h = "cacheWrite1h" in rec or "cacheWrite1h" in prev
                        if rec["cacheWrite"] > 0 and has_cw1h:
                            rec["cacheWrite1h"] = min(max(rec.get("cacheWrite1h", 0), prev.get("cacheWrite1h", 0)), rec["cacheWrite"])
                        elif "cacheWrite1h" in rec:
                            rec.pop("cacheWrite1h", None)
                        req_in = rec.get("requestInputTokens")
                        prev_req_in = prev.get("requestInputTokens")
                        if req_in == rec["input"]:
                            rec["requestInputTokens"] = req_in
                        elif prev_req_in == rec["input"]:
                            rec["requestInputTokens"] = prev_req_in
                        else:
                            rec.pop("requestInputTokens", None)
                        if rec["kind"] != "activity":
                            rec["observedAt"] = min(rec["observedAt"], prev["observedAt"])
                            rec["day"] = prev["day"]
                        if rec == prev:
                            continue
                    rev += 1
                    self.conn.execute(
                        "INSERT OR REPLACE INTO records VALUES(?, ?, ?, ?, ?)",
                        (node_id, rec["id"], rec["day"], rev, encode_json(rec))
                    )
                    acc = account_key(rec.get("accountKey"))
                    if (acc and rec["provider"] == "gemini" and rec["kind"] == "usage"
                            and rec["auth"] == "oauth" and rec.get("subscriptionEligible", True)):
                        self.conn.execute("INSERT OR REPLACE INTO gemini_usage_accounts VALUES(?,?,?,?)", (node_id, rec["id"], acc, rec["observedAt"]))
                    elif rec["provider"] == "gemini" and rec["kind"] == "usage":
                        self.conn.execute("DELETE FROM gemini_usage_accounts WHERE node=? AND id=?", (node_id, rec["id"]))
                self.set_meta("revision", rev)

                old_tasks = [r[0] for r in self.conn.execute("SELECT payload FROM live_tasks WHERE node=? ORDER BY id", (node_id,)).fetchall()]
                self.conn.execute("DELETE FROM live_tasks WHERE node=?", (node_id,))
                for task in live_tasks:
                    self.conn.execute(
                        "INSERT OR REPLACE INTO live_tasks VALUES(?, ?, ?, ?)",
                        (node_id, task["id"], float(task["updatedAt"]), encode_json(task))
                    )
                new_tasks = [encode_json(t) for t in sorted(live_tasks, key=lambda x: x["id"])]

                if "gemini" in allowed:
                    active = account_key(payload.get("geminiAccountKey"))
                    scope = self.conn.execute("SELECT account,observed FROM gemini_node_scope WHERE node=?", (node_id,)).fetchone()
                    scope_changed = (scope[0] if scope else None) != active
                    if scope_changed:
                        self.conn.execute("DELETE FROM gemini_node_scope WHERE node=?", (node_id,))
                        if active:
                            self.conn.execute("INSERT INTO gemini_node_scope VALUES(?,?,?,?)",
                                              (node_id, active, now, encode_json({"windows": [], "planTier": None})))
                    evidence = payload.get("geminiValuation")
                    if active and isinstance(evidence, dict) and evidence.get("accountScoped") is True and evidence.get("accountKey") == active:
                        windows = evidence.get("windows", [])
                        if not isinstance(windows, list) or len(windows) > 1000 or not all(valid_usage_window(w) for w in windows):
                            raise ValueError("Gemini 周限窗口无效")
                        latest = max((w["lastAt"] for w in windows), default=0)
                        data = {"windows": windows, "planTier": sanitize_text(evidence.get("planTier"), 40) or None}
                        self.conn.execute("INSERT OR REPLACE INTO gemini_node_scope VALUES(?,?,?,?)",
                                          (node_id, active, latest, encode_json(data)))
                cval = payload.get("claudeValuation")
                if "claude" in allowed and isinstance(cval, dict):
                    for win in (cval.get("windows") or [])[:40]:
                        if isinstance(win, dict) and isinstance(win.get("resetsAt"), (int, float)):
                            self.conn.execute(
                                "INSERT OR REPLACE INTO claude_val_windows VALUES(?, ?, ?)",
                                (node_id, float(win["resetsAt"]), encode_json(win))
                            )

                self.conn.execute("""
                    UPDATE nodes SET
                        detected_providers=?, probe_version=?, platform=?, last_seen=?,
                        warnings=?, quotas=?, gemini_plan=CASE WHEN ? OR ?!='' THEN ? ELSE gemini_plan END,
                        codex_auth=COALESCE(?,codex_auth)
                    WHERE id=?
                """, (
                    encode_json(clean_detected), probe_ver, plat, now,
                    encode_json(clean_warnings), new_quotas_json,
                    scope_changed, gemini_plan, gemini_plan, codex_auth, node_id
                ))
                self.conn.execute("DELETE FROM records WHERE day<?", (cutoff_day,))
                self.conn.execute("DELETE FROM gemini_val_usage WHERE at<?", (now - 70 * 86400,))

                auth_changed = codex_auth is not None and codex_auth != prev_node[4]
                if scope_changed or auth_changed or old_quotas_json != new_quotas_json or old_tasks != new_tasks:
                    live_rev = int(self.get_meta("liveRevision", "0")) + 1
                    self.set_meta("liveRevision", live_rev)
                    self.conn.commit()
                    self.condition.notify_all()
                else:
                    self.conn.commit()
                if "claude" in allowed:
                    shared = self.exchange_claude_display(node_id, payload.get("claudeQuotaSync"), now)
                    if isinstance(payload.get("claudeQuotaSync"), dict):
                        reply["claudeQuotaSync"] = shared
                return reply
            except Exception:
                self.conn.rollback()
                raise

    def _nodes_list_locked(self):
        now = time.time()
        rows = self.conn.execute("""
            SELECT id, name, enabled, providers, bridge_statusline, detected_providers,
                   probe_version, platform, last_seen, warnings, quotas, gemini_plan, codex_auth
            FROM nodes ORDER BY name, id
        """).fetchall()
        result = []
        for row in rows:
            last_seen = float(row[8])
            result.append({
                "id": row[0],
                "name": row[1],
                "enabled": bool(row[2]),
                "enabledProviders": [p for p in row[3].split(",") if p in VALID_PROVIDERS],
                "bridgeStatusLine": bool(row[4]),
                "detectedProviders": json.loads(row[5] or "[]"),
                "probeVersion": row[6],
                "platform": row[7],
                "lastSeenAt": last_seen if last_seen > 0 else None,
                "online": last_seen > 0 and (now - last_seen) <= 95,
                "warnings": json.loads(row[9] or "[]"),
                "quotas": json.loads(row[10] or "[]"),
                "geminiPlan": row[11] or None,
                "currentCodexAuthentication": row[12]
            })
        return result

    def _live_tasks_locked(self):
        now = time.time()
        rows = self.conn.execute("""
            SELECT l.node, l.payload, n.last_seen
            FROM live_tasks l JOIN nodes n ON n.id=l.node
            WHERE n.enabled=1
        """).fetchall()
        grouped = {}
        for node_id, raw, last_seen in rows:
            task = json.loads(raw)
            if task.get("state") in ("running", "waiting") and (now - float(last_seen)) > 120:
                task["state"] = "unknown"
            grouped.setdefault(node_id, []).append(task)
        return grouped

    def _gemini_evidence(self, requested):
        scopes = self.conn.execute("""
            SELECT s.account,s.evidence FROM gemini_node_scope s JOIN nodes n ON n.id=s.node
            WHERE n.enabled=1 AND instr(','||n.providers||',', ',gemini,')>0
            ORDER BY s.observed DESC,s.node
        """).fetchall()
        account = requested or (scopes[0][0] if scopes else None)
        evidence = [json.loads(raw) for key, raw in scopes if key == account]
        rows = self.conn.execute("""
            SELECT r.payload FROM gemini_usage_accounts a JOIN records r ON r.node=a.node AND r.id=a.id
            JOIN nodes n ON n.id=a.node JOIN gemini_node_scope s ON s.node=a.node
            WHERE a.account=? AND a.at>=? AND n.enabled=1 AND instr(','||n.providers||',', ',gemini,')>0
            ORDER BY a.at DESC,a.id,a.node
        """, (account, time.time() - 70 * 86400))
        unique = {}
        for (raw,) in rows:
            r = json.loads(raw)
            if r.get("subscriptionEligible", True) and r["id"] not in unique:
                unique[r["id"]] = {"id": r["id"], "at": r["observedAt"], "model": r["model"],
                                   "tokens": {"input": r["input"], "cached": r["cacheRead"],
                                              "cacheWrite": r["cacheWrite"], "output": r["output"]}}
                if len(unique) > 60000:
                    break
        return {"accountScoped": True, "accountKey": account, "windows": [w for e in evidence for w in e["windows"]],
                "records": list(unique.values())[:60000], "truncated": len(unique) > 60000,
                "planTier": next((e["planTier"] for e in evidence if e["planTier"]), None)}

    def pull(self, epoch, cursor, limit, gemini_account=None):
        with self.lock:
            actual_epoch = self.get_meta("epoch")
            revision = int(self.get_meta("revision", "0"))
            live_revision = int(self.get_meta("liveRevision", "0"))
            reset = (epoch != actual_epoch) or cursor < 0 or cursor > revision
            start = 0 if reset else cursor
            rows = self.conn.execute(
                "SELECT revision, node, payload FROM records WHERE revision>? ORDER BY revision LIMIT ?",
                (start, limit + 1)
            ).fetchall()
            more = len(rows) > limit
            rows = rows[:limit]
            next_cursor = rows[-1][0] if more and rows else revision
            records = []
            for _, node_id, raw in rows:
                item = json.loads(raw)
                item["nodeId"] = node_id
                records.append(item)
            cwin_rows = self.conn.execute("""
                SELECT w.node, w.payload FROM claude_val_windows w
                JOIN nodes n ON n.id=w.node WHERE n.enabled=1 AND instr(','||n.providers||',', ',claude,')>0
            """).fetchall()
            return {
                "protocol": HUB_PROTOCOL,
                "epoch": actual_epoch,
                "cursor": next_cursor,
                "liveRevision": live_revision,
                "reset": reset,
                "hasMore": more,
                "generatedAt": time.time(),
                "retentionDays": RETENTION_DAYS,
                "nodes": self._nodes_list_locked(),
                "records": records,
                "liveTasks": self._live_tasks_locked(),
                "geminiValuation": self._gemini_evidence(gemini_account),
                "claudeValuation": {
                    "windows": [json.loads(r[1]) for r in cwin_rows],
                    "records": []
                }
            }

    def wait_events(self, since_revision, timeout_sec):
        deadline = time.monotonic() + max(0.0, min(30.0, timeout_sec))
        with self.condition:
            while int(self.get_meta("liveRevision", "0")) <= since_revision:
                remaining = deadline - time.monotonic()
                if remaining <= 0:
                    break
                self.condition.wait(remaining)
            return {
                "protocol": HUB_PROTOCOL,
                "liveRevision": int(self.get_meta("liveRevision", "0")),
                "sentAt": time.time(),
                "geminiAccountKey": next((r[0] for r in self.conn.execute("""
                    SELECT s.account FROM gemini_node_scope s JOIN nodes n ON n.id=s.node
                    WHERE n.enabled=1 AND instr(','||n.providers||',', ',gemini,')>0
                    ORDER BY s.observed DESC,s.node LIMIT 1
                """)), None),
                "nodes": self._nodes_list_locked(),
                "liveTasks": self._live_tasks_locked()
            }


class HubHTTPServer(socketserver.ThreadingMixIn, http.server.HTTPServer):
    daemon_threads = True
    request_queue_size = 32

    def __init__(self, address, store, behind_local_proxy=False):
        self.store = store
        self.behind_local_proxy = behind_local_proxy
        self.bundled_probe = build_bundled_probe_script()
        self.slots = threading.BoundedSemaphore(24)
        super().__init__(address, HubHandler)

    def get_request(self):
        conn, addr = super().get_request()
        conn.settimeout(35)
        return conn, addr

    def process_request(self, request, client_address):
        if not self.slots.acquire(blocking=False):
            self.shutdown_request(request)
            return
        try:
            super().process_request(request, client_address)
        except Exception:
            self.slots.release()
            raise

    def process_request_thread(self, request, client_address):
        try:
            super().process_request_thread(request, client_address)
        finally:
            self.slots.release()

    def handle_error(self, request, client_address):
        pass


class HubHandler(http.server.BaseHTTPRequestHandler):
    server_version = "CodexBarHub/2"
    sys_version = ""

    def log_message(self, fmt, *args):
        pass

    def client_ip(self):
        peer = self.client_address[0]
        if self.server.behind_local_proxy and peer in ("127.0.0.1", "::1"):
            real = self.headers.get("X-Real-IP", "").strip()
            if real:
                return real[:64]
        return peer

    def send_bytes(self, status, body, content_type="application/json; charset=utf-8", compressed=False):
        self.send_response(status)
        if compressed:
            self.send_header("Content-Encoding", "gzip")
        self.send_header("Content-Type", content_type)
        self.send_header("Cache-Control", "no-store")
        self.send_header("X-Content-Type-Options", "nosniff")
        self.send_header("Content-Length", str(len(body)))
        self.send_header("Connection", "close")
        self.end_headers()
        self.wfile.write(body)
        self.close_connection = True

    def respond(self, status, payload):
        self.send_bytes(status, encode_json(payload).encode("utf-8"))

    def read_bounded_body(self):
        try:
            length = int(self.headers.get("Content-Length", "-1"))
        except ValueError:
            return None
        if length < 0 or length > MAX_BODY_BYTES:
            return None
        data = b""
        while len(data) < length:
            chunk = self.rfile.read(min(65536, length - len(data)))
            if not chunk:
                return None
            data += chunk
        return data

    def require_viewer_auth(self):
        ip = self.client_ip()
        if not self.server.store.allow_attempt(ip):
            self.respond(429, {"error": "rate_limited"})
            return False
        if not self.server.store.verify_read_token(self.headers.get("Authorization", "")):
            self.server.store.record_auth_failure(ip)
            self.respond(401, {"error": "unauthorized"})
            return False
        return True

    def do_GET(self):
        parsed = urllib.parse.urlsplit(self.path)
        if parsed.path == "/healthz":
            self.respond(200, {"ok": True, "protocol": HUB_PROTOCOL})
            return
        if parsed.path == "/probe.py":
            self.send_bytes(200, self.server.bundled_probe, "text/x-python; charset=utf-8")
            return
        if parsed.path == "/install.sh":
            self.send_bytes(200, INSTALL_SH_TEMPLATE.encode("utf-8"), "text/x-shellscript; charset=utf-8")
            return
        if parsed.path == "/v1/pull":
            if not self.require_viewer_auth():
                return
            try:
                query = urllib.parse.parse_qs(parsed.query, max_num_fields=4, keep_blank_values=True)
                cursor = int(query.get("cursor", ["0"])[0])
                limit = int(query.get("limit", ["1500"])[0])
                epoch = query.get("epoch", [""])[0]
                if not (0 <= cursor <= 2 ** 62) or not (1 <= limit <= 3000) or len(epoch) > 40:
                    raise ValueError()
                account = query.get("geminiAccount", [None])[0]
                if account is not None and not account_key(account):
                    raise ValueError()
                self.respond(200, self.server.store.pull(epoch, cursor, limit, account))
            except ValueError:
                self.respond(400, {"error": "invalid_query"})
            return
        if parsed.path == "/v1/events":
            if not self.require_viewer_auth():
                return
            try:
                query = urllib.parse.parse_qs(parsed.query, max_num_fields=3, keep_blank_values=True)
                rev = int(query.get("revision", ["0"])[0])
                timeout = float(query.get("timeout", ["25"])[0])
                if rev < 0 or not math.isfinite(timeout):
                    raise ValueError()
                self.respond(200, self.server.store.wait_events(rev, timeout))
            except ValueError:
                self.respond(400, {"error": "invalid_query"})
            return
        self.respond(404, {"error": "not_found"})

    def do_POST(self):
        parsed = urllib.parse.urlsplit(self.path)
        ip = self.client_ip()
        if not self.server.store.allow_attempt(ip):
            self.respond(429, {"error": "rate_limited"})
            return
        body = self.read_bounded_body()
        if body is None:
            self.respond(413, {"error": "invalid_body_length"})
            return

        if parsed.path == "/v1/push":
            node_info = self.server.store.verify_node_push(
                self.headers.get("X-CodexBar-Node", ""),
                self.headers.get("X-CodexBar-Timestamp", ""),
                self.headers.get("X-CodexBar-Nonce", ""),
                self.headers.get("X-CodexBar-Signature", ""),
                body
            )
            if node_info is None:
                self.server.store.record_auth_failure(ip)
                self.respond(401, {"error": "unauthorized"})
                return
            try:
                payload = json.loads(body)
                if not isinstance(payload, dict) or payload.get("protocol") != HUB_PROTOCOL:
                    raise ValueError("协议版本不匹配")
                if "codexHistoryPart" in payload:
                    self.respond(200, self.server.store.accept_codex_history(node_info, payload["codexHistoryPart"]))
                else:
                    self.respond(200, self.server.store.ingest_push(node_info, payload))
            except (ValueError, TypeError, RecursionError, zlib.error) as err:
                self.respond(400, {"error": str(err)[:160]})
            return

        if parsed.path in ("/v1/nodes/upsert", "/v1/nodes/delete", "/v1/claude-quota", "/v1/codex-history"):
            if not self.require_viewer_auth():
                return
            try:
                payload = json.loads(body)
                if not isinstance(payload, dict):
                    raise ValueError("请求格式无效")
                if parsed.path == "/v1/codex-history":
                    result = self.server.store.request_codex_history(payload)
                    if isinstance(result, bytes):
                        self.send_bytes(200, result, compressed=True)
                    else:
                        self.respond(200, result)
                elif parsed.path == "/v1/claude-quota":
                    self.server.store.publish_claude_display(payload)
                    self.respond(200, {"ok": True})
                elif parsed.path == "/v1/nodes/upsert":
                    nodes = self.server.store.upsert_node(payload)
                    self.respond(200, {"ok": True, "nodes": nodes})
                else:
                    node_id = str(payload.get("id") or "").strip()
                    if not re.fullmatch(r"[A-Za-z0-9_.-]{1,80}", node_id):
                        raise ValueError("节点标识无效")
                    self.server.store.delete_node(node_id)
                    self.respond(200, {"ok": True})
            except ValueError as err:
                self.respond(400, {"error": str(err)[:160]})
            return

        self.respond(404, {"error": "not_found"})


def run_server(args):
    os.umask(0o077)
    token_hash = args.read_token_hash.strip()
    if args.read_token_file:
        raw = args.read_token_file.read_text().strip()
        if len(raw) < 24:
            raise ValueError("管理密钥长度不足")
        token_hash = hash_read_token(raw)
    elif os.environ.get("CODEXBAR_HUB_READ_TOKEN"):
        token_hash = hash_read_token(os.environ["CODEXBAR_HUB_READ_TOKEN"])
    if token_hash and not re.fullmatch(r"[0-9a-f]{64}", token_hash):
        raise ValueError("管理密钥摘要格式无效")

    store = HubStore(args.state_dir, read_token_hash=token_hash or None)
    if not store.get_meta("readTokenHash"):
        store.close()
        raise ValueError("中枢尚未配置管理密钥摘要")
    server = HubHTTPServer((args.listen, args.port), store, behind_local_proxy=(args.listen == "127.0.0.1"))

    def shutdown_handler(signum, frame):
        threading.Thread(target=server.shutdown, daemon=True).start()

    signal.signal(signal.SIGTERM, shutdown_handler)
    signal.signal(signal.SIGINT, shutdown_handler)
    try:
        server.serve_forever(poll_interval=0.5)
    finally:
        server.server_close()
        store.close()


def main():
    p = argparse.ArgumentParser(description="CodexBar 多节点汇聚中枢服务")
    p.add_argument("command", nargs="?", default="serve", choices=("serve", "generate-read-token"))
    p.add_argument("--state-dir", type=pathlib.Path, default=pathlib.Path("/var/lib/codexbar-hub"))
    p.add_argument("--listen", default="127.0.0.1")
    p.add_argument("--port", type=int, default=18765)
    p.add_argument("--read-token-file", type=pathlib.Path, help="控制中心管理密钥文件")
    p.add_argument("--read-token-hash", default="", help="控制中心管理密钥的 SHA-256 哈希")
    args = p.parse_args()
    if args.command == "generate-read-token":
        raw = "cbr_" + secrets.token_hex(24)
        print(encode_json({"readToken": raw, "readTokenHash": hash_read_token(raw)}))
        return
    run_server(args)


if __name__ == "__main__":
    main()

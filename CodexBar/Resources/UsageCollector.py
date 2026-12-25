#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""CodexBar 的本地统计采集器, 只输出白名单元数据"""

import argparse
import bisect
import datetime as dt
import hashlib
import json
import math
import os
import pathlib
import re
import shlex
import shutil
import sqlite3
from stat import S_ISREG
import sys
import time
import tempfile
import urllib.parse
import uuid

PROTOCOL = 1
RETENTION_DAYS = 210
MAX_LINE = 4 * 1024 * 1024
VALID_PROVIDERS = ("codex", "claude", "gemini")
GEMINI_SWITCH_RE = re.compile(r"`Model Selection` from (.+?) to ([^.\n<]+)")
COUNTERS = ("input", "output", "cacheRead", "cacheWrite", "reasoning", "turns",
            "tools", "permissions", "compactions", "subagents", "durationMs")


def lock_file(file, *, shared=False, blocking=False):
    if sys.platform != "win32":
        import fcntl
        mode = fcntl.LOCK_SH if shared else fcntl.LOCK_EX
        fcntl.flock(file, mode if blocking else mode | fcntl.LOCK_NB)
        return
    import msvcrt
    # Windows 锁从当前位置开始, 读配置也短暂独占同一个字节
    fd = file if isinstance(file, int) else file.fileno()
    os.lseek(fd, 0, os.SEEK_SET)
    try:
        msvcrt.locking(fd, msvcrt.LK_LOCK if blocking else msvcrt.LK_NBLCK, 1)
    except PermissionError as error:
        raise BlockingIOError from error


def parse_providers(raw):
    items = [item.strip() for item in (raw or "").split(",") if item.strip()]
    if not items or any(item not in VALID_PROVIDERS for item in items):
        raise ValueError("不支持的统计渠道参数")
    seen = []
    for item in items:
        if item not in seen:
            seen.append(item)
    return seen


def parse_additional_dirs(raw):
    if not isinstance(raw, str) or len(raw.encode("utf-8")) > 128 * 1024:
        raise ValueError("附加数据目录配置过大或格式无效")
    try:
        entries = json.loads(raw)
    except (ValueError, RecursionError):
        raise ValueError("附加数据目录需要 JSON 数组") from None
    return validate_additional_dirs(entries)


def validate_additional_dirs(entries):
    if not isinstance(entries, (tuple, list)) or len(entries) > 64:
        raise ValueError("附加数据目录需要最多 64 项的列表")
    checked = []
    for entry in entries:
        if not isinstance(entry, dict) or entry.keys() - {"provider", "path", "isAPIOnly"}:
            raise ValueError("附加数据目录字段无效")
        provider, path = entry.get("provider"), entry.get("path")
        api_only = entry.get("isAPIOnly", False)
        if provider not in VALID_PROVIDERS or type(api_only) is not bool or (api_only and provider != "codex"):
            raise ValueError("附加数据目录的渠道或身份无效")
        if (not isinstance(path, str) or len(path) > 1024
                or any(ord(c) < 32 or ord(c) == 127 for c in path)):
            raise ValueError("附加数据目录需要使用绝对路径或 ~/ 开头的路径")
        if sys.platform == "win32":
            if not re.match(r"^(?:[A-Za-z]:|~)[\\/]", path):
                raise ValueError("Windows 附加数据目录需要使用盘符绝对路径或 ~/ 开头的路径")
        elif not path.startswith(("/", "~/")):
            raise ValueError("附加数据目录需要使用绝对路径或 ~/ 开头的路径")
        checked.append(dict(provider=provider, path=path, isAPIOnly=api_only))
    return checked


def additional_home_paths(primaries, entries):
    result = {provider: [] for provider in VALID_PROVIDERS}
    seen = {provider: {} for provider in VALID_PROVIDERS}
    for entry in validate_additional_dirs(entries):
        provider = entry["provider"]
        try:
            path = pathlib.Path(entry["path"]).expanduser().resolve()
            primary = pathlib.Path(primaries[provider]).expanduser().resolve()
        except (RuntimeError, ValueError, OSError):
            raise ValueError("附加数据目录无法解析") from None
        if path == primary:
            continue
        api_only = entry["isAPIOnly"]
        if path in seen[provider]:
            if seen[provider][path] != api_only:
                raise ValueError("同一 Codex 目录设置了冲突的登录方式")
            continue
        seen[provider][path] = api_only
        result[provider].append((path, api_only))
    return result


def digest(*parts):
    return hashlib.sha256(json.dumps(parts, separators=(",", ":")).encode()).hexdigest()


def text(value, limit=120):
    if not isinstance(value, str):
        return ""
    return "".join(c for c in value if c.isprintable())[:limit]


def number(value):
    if isinstance(value, bool) or not isinstance(value, (int, float)):
        return 0
    return int(value) if math.isfinite(value) and 0 <= value <= 10 ** 15 else 0


def timestamp(value):
    if not isinstance(value, str):
        return None
    try:
        normalized = re.sub(r"(\.\d{6})\d+", r"\1", value.replace("Z", "+00:00"))
        return dt.datetime.fromisoformat(normalized).astimezone(dt.timezone.utc)
    except (ValueError, OverflowError):
        return None


def encode(value):
    return json.dumps(value, ensure_ascii=False, separators=(",", ":"), allow_nan=False)


CLAUDE_WINDOWS = (("five_hour", "5h", 18000), ("seven_day", "7d", 604800))


def native_claude_cache(home):
    path = home / "ccline/.native_usage.json"
    if path.is_symlink() or path.parent.is_symlink() or not path.is_file():
        return {}
    try:
        with path.open("rb") as stream:
            data = stream.read(65537)
        value = json.loads(data) if len(data) <= 65536 else None
        return value if isinstance(value, dict) else {}
    except (OSError, ValueError, RecursionError):
        return {}


def read_claude_live_quota(home):
    path = home / "codexbar-usage/live-state.json"
    if path.is_symlink() or path.parent.is_symlink() or not path.is_file():
        return None
    try:
        with path.open("rb") as stream:
            data = stream.read(MAX_LINE + 1)
        value = json.loads(data) if len(data) <= MAX_LINE else None
        quota = value.get("latestQuota") if isinstance(value, dict) else None
        if isinstance(quota, dict) and quota.get("provider") == "claude" and isinstance(quota.get("windows"), list):
            return quota
    except (OSError, ValueError, RecursionError):
        pass
    return None


def clean_claude_snapshot(value, now):
    result = {}
    for key, _, duration in CLAUDE_WINDOWS:
        sample = value.get(key) if isinstance(value, dict) else None
        if not isinstance(sample, dict):
            continue
        used = sample.get("used_percentage")
        at, reset = sample.get("observed_at"), sample.get("resets_at")
        if (type(used) in (float, int) and 0 <= used <= 100 and type(at) is int and type(reset) is int
                and 0 < at <= now and at < reset <= at + duration + 60 and (key == "five_hour" or reset > now)):
            result[key] = {"observed_at": at, "used_percentage": used, "resets_at": reset}
    if "seven_day" in result:
        cut = value.get("cleared_at")
        if type(cut) is int and 0 < cut <= result["seven_day"]["observed_at"] and now - cut < 604800:
            result["cleared_at"] = cut
    return result


def claude_snapshot_quota(snapshot):
    windows = []
    for key, label, _ in CLAUDE_WINDOWS:
        sample = snapshot.get(key)
        if sample:
            windows.append({"name": label, "usedPercent": sample["used_percentage"],
                            "resetsAt": sample["resets_at"], "observedAt": sample["observed_at"]})
    if not windows:
        return None
    return {"provider": "claude", "observedAt": max(w["observedAt"] for w in windows), "windows": windows}


def merge_claude_quota(incoming, previous, now, *, live=False):
    # 两个窗口可以独立缺失, 只给不同时间的窗口附加原始采样时间
    def samples(quota):
        result = {}
        for w in quota.get("windows", []):
            if not isinstance(w, dict):
                continue
            name = w.get("name")
            at = w.get("observedAt", quota.get("observedAt", 0))
            used, reset = w.get("usedPercent"), w.get("resetsAt")
            if (name not in ("5h", "7d") or type(at) not in (float, int) or not 0 < at <= now
                    or type(used) not in (float, int) or not 0 <= used <= 100):
                continue
            if reset is not None and (type(reset) not in (int, float) or not 0 < reset <= at + (18060 if name == "5h" else 604860)):
                continue
            result[name] = {"name": name, "observedAt": at, "usedPercent": used, "resetsAt": reset}
        return result

    old, new = samples(previous or {}), samples(incoming)
    if not new:
        return previous or None

    def reset(pair, name):
        return pair.get(name, {}).get("resetsAt") or 0

    # 新短窗的配对周读数优先于旧短窗的重绘, 同周清零交给周账本确认
    old_five, new_five = reset(old, "5h"), reset(new, "5h")
    paired = min(old_five, new_five) > now and old_five != new_five
    same_week = reset(new, "7d") == reset(old, "7d") > now
    # 同机实时状态已经按会话排除了重绘, 旧增量库的单窗时间可能停留在清零前的高值上
    live_short_current = (live and new_five == old_five and new_five > now
                          and (new["5h"]["usedPercent"], new["5h"]["observedAt"])
                          >= (old["5h"]["usedPercent"], old["5h"]["observedAt"]))

    def zero(pair):
        return all(pair.get(name, {}).get("usedPercent") == 0 for name in ("5h", "7d"))

    chosen = []
    for _, name, _ in CLAUDE_WINDOWS:
        prior, current = old.get(name), new.get(name)
        if not prior or not current:
            winner = current or prior
        else:
            a, b = reset(old, name), reset(new, name)
            if name == "7d" and a == b and paired:
                take = new_five > old_five
            elif name == "7d" and same_week and live_short_current and current["usedPercent"] != prior["usedPercent"]:
                take = True
            elif name == "7d" and a == b and current["observedAt"] < prior["observedAt"]:
                # 增量扫描按文件从新到旧进行, 旧日的高值可能属于清零前
                take = False
            elif a == b and a > now:
                if same_week and zero(old) != zero(new):
                    take = current["observedAt"] > prior["observedAt"]
                else:
                    take = current["usedPercent"] > prior["usedPercent"]
            elif a and b:
                take = b > a
            elif a or b:
                take = current["observedAt"] >= a if a else prior["observedAt"] < b
            else:
                take = current["observedAt"] > prior["observedAt"]
            winner = current if take else prior
        if winner:
            chosen.append(winner)
    at = max(w["observedAt"] for w in chosen)
    for w in chosen:
        if w["observedAt"] == at:
            del w["observedAt"]
    return {"provider": "claude", "observedAt": at, "windows": chosen}


def keep_expired_gemini_window(incoming, previous, now):
    if (not previous or incoming.get("provider") != "gemini" or not incoming.get("accountKey")
            or incoming["accountKey"] != previous.get("accountKey")
            or any(w.get("name") == "5h" for w in incoming["windows"])):
        return incoming
    for window in previous.get("windows", []):
        if window.get("name") != "5h":
            continue
        at = window.get("observedAt", previous["observedAt"])
        reset = window.get("resetsAt") or 0
        if at < reset <= now and at <= incoming["observedAt"]:
            return dict(incoming, windows=[dict(window, observedAt=at)] + incoming["windows"])
    return incoming


def gemini_quota_priority(quota, now):
    observed = quota.get("observedAt", 0)
    window = next((w for w in quota.get("windows", []) if w.get("name") == "5h"), {})
    reset = window.get("resetsAt") or 0
    complete = 0 <= now - observed < 5 * 3600 and reset > now
    # 已知窗口结束后, 过期之前的无时间缓存不能让旧用量重新出现
    evidence = max(observed, reset) if 0 < reset <= now else observed
    # 状态栏重绘可能重报旧缓存, 同等完整的记录先按额度窗口排序
    weekly_reset = next((w.get("resetsAt") or 0 for w in quota.get("windows", []) if w.get("name") == "7d"), 0)
    return complete, reset if complete else 0, weekly_reset if complete else 0, evidence, observed


def prefer_quota(incoming, previous, now):
    current = gemini_quota_priority(incoming, now)
    prior = gemini_quota_priority(previous, now)
    return current >= prior


def state_directory():
    root = pathlib.Path(os.environ.get("XDG_STATE_HOME", str(pathlib.Path.home() / ".local/state")))
    return root / "codexbar-usage"


def codex_login_mode(value):
    if value in ("chatgpt", "chatgptAuthTokens"):
        return "oauth"
    if value in ("apikey", "apiKey", "api_key"):
        return "api"
    return "unknown"


def codex_provider_origin(settings):
    provider = settings.get("model_provider_id", settings.get("model_provider"))
    if isinstance(provider, str) and provider:
        return provider if provider in ("openai", "unknown") else digest("codex-provider", provider)
    return None


def has_codex_plan(limits):
    if not isinstance(limits, dict) or limits.get("limit_id") not in (None, "codex"):
        return False
    plan = limits.get("plan_type")
    return isinstance(plan, str) and 0 < len(plan) <= 64 and plan.strip().lower() not in ("", "unknown", "none", "api", "apikey", "api_key")


def codex_authentication_type(home):
    path = home / "auth.json"
    if path.is_symlink():
        return "unknown"
    try:
        with path.open("rb") as stream:
            data = stream.read(65537)
        if len(data) > 65536:
            return "unknown"
        value = json.loads(data)
        return codex_login_mode(value.get("auth_mode"))
    except (OSError, ValueError, AttributeError):
        pass
    return "unknown"


def gemini_authentication_type(home, legacy_default=True):
    path = home / "settings.json"
    if path.is_symlink():
        return "unknown"
    try:
        if path.is_file():
            with path.open("rb") as stream:
                data = stream.read(65537)
            if len(data) <= 65536:
                value = json.loads(data)
                if isinstance(value, dict) and value.get("modelProvider") == "gemini":
                    return "api"
        if legacy_default and ((home / "brain").is_dir() or (home / "installation_id").is_file() or path.is_file()):
            return "oauth"
    except (OSError, ValueError, AttributeError):
        pass
    return "unknown"


def logged_auth(value):
    if value in ("api", "apikey", "apiKey", "api_key"):
        return "api"
    if value in ("oauth", "claude.ai"):
        return "oauth"
    return None


def claude_record_auth(row, is_extra):
    mode = logged_auth(row.get("auth")) or logged_auth(row.get("auth_mode")) or logged_auth(row.get("authMethod"))
    if mode:
        return mode
    if not is_extra:
        return "oauth"
    limits = row.get("rateLimits", row.get("rate_limits"))
    if isinstance(limits, dict):
        for key in ("five_hour", "seven_day"):
            window = limits.get(key)
            if isinstance(window, dict):
                used = window.get("used_percentage", window.get("used_percent", window.get("utilization")))
                if type(used) in (float, int) and 0 <= used <= 100:
                    return "oauth"
    return "unknown"


def workspace_project_name(raw):
    values = []
    if isinstance(raw, str) and raw.strip():
        try:
            parsed = json.loads(raw)
            values = parsed if isinstance(parsed, list) else [raw]
        except ValueError:
            values = [raw]
    elif isinstance(raw, list):
        values = raw
    for item in values:
        if not isinstance(item, str) or not item.strip():
            continue
        candidate = item.strip()
        if candidate.startswith("file://"):
            candidate = urllib.parse.unquote(urllib.parse.urlsplit(candidate).path)
        name = text(pathlib.PurePath(candidate.rstrip("/") or "未知").name)
        if name:
            return name
    return ""


def load_gemini_metadata(home):
    result = {}
    meta_file = home / "cache/conversation_metadata.json"
    if meta_file.is_file() and not meta_file.is_symlink() and not meta_file.parent.is_symlink():
        try:
            with meta_file.open("rb") as stream:
                data = stream.read(8 * 1024 * 1024 + 1)
            if len(data) <= 8 * 1024 * 1024:
                outer = json.loads(data)
                if isinstance(outer, dict):
                    for inner in outer.values():
                        if not isinstance(inner, dict):
                            continue
                        for cid, entry in inner.items():
                            summary = entry.get("summary") if isinstance(entry, dict) else None
                            if not isinstance(summary, dict):
                                continue
                            project = workspace_project_name(summary.get("WorkspaceURIs"))
                            result[cid] = {
                                "project": project,
                                "subagent": bool(entry.get("is_internal")) or bool(summary.get("Internal"))
                            }
        except (OSError, ValueError, TypeError):
            pass
    db_path = home / "conversation_summaries.db"
    if db_path.is_file() and not db_path.is_symlink():
        connection = None
        try:
            connection = sqlite3.connect(db_path.resolve().as_uri() + "?mode=ro", uri=True, timeout=0.3)
            connection.execute("PRAGMA query_only=ON")
            connection.execute("PRAGMA trusted_schema=OFF")
            parent_links = {}
            try:
                for child_id, par_id in connection.execute("SELECT conversation_id, parent_id FROM conversation_parents LIMIT 20000"):
                    if isinstance(child_id, str) and child_id and isinstance(par_id, str) and par_id:
                        parent_links[child_id] = par_id
            except sqlite3.Error:
                pass
            rows = connection.execute(
                "SELECT conversation_id, workspace_uris, parent_conversation_id, nesting_depth FROM conversation_summaries LIMIT 20000"
            ).fetchall()
            for cid, uris, parent_id, depth in rows:
                if not isinstance(cid, str) or not cid:
                    continue
                prev = result.get(cid, {})
                project = workspace_project_name(uris) or prev.get("project", "")
                resolved_parent = parent_id if isinstance(parent_id, str) and parent_id else parent_links.get(cid, "")
                subagent = bool(resolved_parent) or (isinstance(depth, int) and depth > 0) or prev.get("subagent", False)
                result[cid] = {"project": project, "subagent": subagent, "parent": resolved_parent}
        except (OSError, sqlite3.Error, ValueError):
            pass
        finally:
            if connection is not None:
                connection.close()
    return result


def load_gemini_account_context(gemini_home, meta_map=None, ledger_path=None, spans_out=None, session_evidence_only=False):
    home = gemini_home.expanduser()
    cid_owners = {}
    session_owners = {}
    known_accounts = set()
    active_account = None
    anchor_points = []

    def associate(session, account):
        previous = session_owners.get(session)
        session_owners[session] = account if previous is None or previous == account else ""
        known_accounts.add(account)

    if ledger_path and ledger_path.is_file():
        conn = None
        try:
            conn = sqlite3.connect(ledger_path.resolve().as_uri() + "?mode=ro", uri=True, timeout=1)
            # 主动额度来自账号, 没有对应的会话. 切换账号时保留每个真实观测点
            query = """SELECT session, MIN(at), MAX(at), account FROM samples
                       WHERE account IS NOT NULL AND session NOT GLOB 'active:*' GROUP BY session, account
                       UNION ALL SELECT NULL, at, at, account FROM samples WHERE session GLOB 'active:*' AND account IS NOT NULL"""
            for session, min_at, max_at, account in conn.execute(query):
                if isinstance(account, str) and re.fullmatch(r"[0-9a-f]{64}", account):
                    if session is None:
                        known_accounts.add(account)
                    else:
                        associate(session, account)
                    if isinstance(min_at, (int, float)) and min_at > 0:
                        anchor_points.append((float(min_at), account))
                    if isinstance(max_at, (int, float)) and max_at > min_at:
                        anchor_points.append((float(max_at), account))
        except sqlite3.Error:
            pass
        finally:
            if conn is not None:
                conn.close()

    cache_path = home / "cache/statusline_v2_cache.json"
    if cache_path.is_file() and not cache_path.is_symlink() and not cache_path.parent.is_symlink():
        try:
            with cache_path.open("rb") as stream:
                raw = stream.read(8 * 1024 * 1024 + 1)
            raw_cache = json.loads(raw) if len(raw) <= 8 * 1024 * 1024 else {}
            owners = raw_cache.get("owners") if isinstance(raw_cache, dict) else None
            if isinstance(owners, dict):
                for cid, raw_email in owners.items():
                    if isinstance(cid, str) and cid and isinstance(raw_email, str) and raw_email.strip():
                        acc = digest("gemini-account", raw_email.strip().lower())
                        cid_owners[cid] = acc
                        associate(digest("gemini-session", cid), acc)
                        known_accounts.add(acc)
        except (OSError, ValueError, TypeError):
            pass

    live_path = home / "codexbar-usage/live-state.json"
    if live_path.is_file() and not live_path.is_symlink() and not live_path.parent.is_symlink():
        try:
            with live_path.open("rb") as stream:
                raw = stream.read(8 * 1024 * 1024 + 1)
            live_data = json.loads(raw) if len(raw) <= 8 * 1024 * 1024 else {}
            if isinstance(live_data, dict):
                live_acc = live_data.get("activeAccount")
                if isinstance(live_acc, str) and re.fullmatch(r"[0-9a-f]{64}", live_acc):
                    active_account = live_acc
                    known_accounts.add(live_acc)
                live_owners = live_data.get("owners")
                if isinstance(live_owners, dict):
                    for cid, acc in live_owners.items():
                        if isinstance(cid, str) and cid and isinstance(acc, str) and re.fullmatch(r"[0-9a-f]{64}", acc):
                            cid_owners[cid] = acc
                            associate(digest("gemini-session", cid), acc)
                            known_accounts.add(acc)
        except (OSError, ValueError):
            pass

    signals_dir = home / "codexbar-usage/signals"
    latest_sig_ts = 0.0
    latest_sig_acc = None
    if not session_evidence_only and signals_dir.is_dir() and not signals_dir.is_symlink() and not signals_dir.parent.is_symlink():
        for sig_path in sorted(signals_dir.glob("*.jsonl"), reverse=True)[:75]:
            if sig_path.is_symlink():
                continue
            try:
                with sig_path.open("rb") as stream:
                    for raw_line in stream:
                        if len(raw_line) > MAX_LINE or b'"account"' not in raw_line:
                            continue
                        obj = json.loads(raw_line)
                        if not isinstance(obj, dict):
                            continue
                        acc = obj.get("account")
                        if not isinstance(acc, str) or not re.fullmatch(r"[0-9a-f]{64}", acc):
                            continue
                        known_accounts.add(acc)
                        sess = obj.get("session")
                        if isinstance(sess, str) and len(sess) == 64:
                            associate(sess, acc)
                        parsed_ts = timestamp(obj.get("timestamp"))
                        ts_val = parsed_ts.timestamp() if parsed_ts else 0.0
                        if ts_val > 0:
                            anchor_points.append((ts_val, acc))
                        if ts_val >= latest_sig_ts:
                            latest_sig_ts = ts_val
                            latest_sig_acc = acc
            except (OSError, ValueError):
                continue

    if isinstance(spans_out, list):
        spans_out.clear()
        by_time = {}
        for ts_val, acc in anchor_points:
            prev_acc = by_time.get(ts_val)
            by_time[ts_val] = acc if prev_acc is None or prev_acc == acc else ""
        for ts_val in sorted(by_time):
            acc = by_time[ts_val]
            if spans_out and spans_out[-1][2] == acc and acc != "":
                spans_out[-1][1] = ts_val
            else:
                spans_out.append([ts_val, ts_val, acc])

    if not active_account and latest_sig_acc:
        active_account = latest_sig_acc

    if not session_evidence_only and not active_account and cid_owners:
        best_mtime = 0.0
        brain_dir = home / "brain"
        for cid, acc in cid_owners.items():
            tp = brain_dir / cid / ".system_generated/logs/transcript.jsonl"
            try:
                tm = tp.stat().st_mtime
                if tm > best_mtime:
                    best_mtime = tm
                    active_account = acc
            except OSError:
                continue

    if isinstance(meta_map, dict):
        for cid, info in meta_map.items():
            if cid in cid_owners or not isinstance(info, dict):
                continue
            parent = info.get("parent")
            depth = 0
            while isinstance(parent, str) and parent and depth < 8:
                if parent in cid_owners:
                    cid_owners[cid] = cid_owners[parent]
                    associate(digest("gemini-session", cid), session_owners.get(digest("gemini-session", parent), ""))
                    break
                parent = (meta_map.get(parent) or {}).get("parent")
                depth += 1

    return active_account, cid_owners, session_owners, known_accounts


def resolve_gemini_record_account(session, observed_at, existing_account, session_owners, spans, active_account, known_accounts):
    # 无状态栏会话仅在同设备唯一账号或同一账号连续确认区间内补齐归属, 切换边界保持隔离
    if session in session_owners:
        return session_owners[session] or None
    if not spans or not isinstance(observed_at, (int, float)) or observed_at < spans[0][0]:
        return existing_account
    starts = [item[0] for item in spans]
    idx = bisect.bisect_right(starts, observed_at) - 1
    if idx < 0:
        return existing_account
    _, end_ts, acc = spans[idx]
    if not acc:
        return None
    if observed_at <= end_ts:
        return acc
    if idx + 1 < len(spans):
        return None
    if active_account == acc and (len(known_accounts) == 1 or observed_at - end_ts <= 7 * 86400):
        return acc
    if active_account and active_account != acc:
        return None
    return existing_account


def apply_codex_settings(scope, settings, include_account):
    origin = codex_provider_origin(settings)
    if origin and scope.get("origin") != origin:
        scope["origin"] = origin
        scope.pop("auth", None)
        scope.pop("account", None)
        scope.pop("pending", None)
        scope.pop("speed", None)
    if "auth_mode" in settings:
        mode = codex_login_mode(settings["auth_mode"])
        if mode != scope.get("auth"):
            scope.pop("pending", None)
            scope.pop("account", None)
            scope.pop("speed", None)
            scope["auth"] = mode
    if "service_tier" in settings:
        tier = settings["service_tier"]
        if tier in ("fast", "priority", "ultrafast"):
            scope["speed"] = "fast" if tier == "priority" else tier
        elif tier in (None, "default", "standard"):
            scope["speed"] = "standard"
        else:
            scope.pop("speed", None)
    if include_account:
        account = settings.get("account_id")
        if isinstance(account, str) and account:
            scope["account"] = digest("codex-account", account)
    model = text(settings.get("model"))
    if model:
        scope["model"] = model


def codex_turn_context(state, payload, typ, sub, include_account):
    defaults = state.setdefault("sessionSettings", {})
    turns = state.setdefault("turnSettings", {})
    raw_turn = payload.get("turn_id")
    turn = digest("codex-value-turn", raw_turn) if isinstance(raw_turn, str) and raw_turn else None
    active = state.get("activeTurn", "")
    if typ == "session_meta":
        apply_codex_settings(defaults, payload, include_account)
        active = state["activeTurn"] = ""
        turns[active] = dict(defaults)
        state.pop("lastRequest", None)
    if sub == "thread_settings_applied":
        settings = payload.get("thread_settings")
        if isinstance(settings, dict):
            previous = dict(defaults)
            apply_codex_settings(defaults, settings, include_account)
            if previous != defaults and state.get("sawUsage"):
                state["changedSettings"] = True
            # 已绑定身份的轮次可晚于设置切换才写入首条回执
            in_flight = turns.get(active, {})
            if turn is None and (in_flight.get("hadUsage") or (active and in_flight.get("boundLogin"))):
                active = state["activeTurn"] = ""
                turns[active] = dict(defaults)
            else:
                apply_codex_settings(turns.setdefault(turn or active, dict(defaults)), settings, include_account)
        state.pop("lastRequest", None)
    if typ == "turn_context" or sub == "task_started":
        if typ == "turn_context" and turn is None:
            turns[""] = dict(defaults)
        active = state["activeTurn"] = turn or ""
        state.pop("lastRequest", None)
        scope = turns.setdefault(active, dict(defaults))
        if typ == "turn_context":
            apply_codex_settings(scope, payload, include_account)
            if (scope.get("auth") in ("api", "oauth") or scope.get("origin") not in (None, "openai", "unknown")
                    or "model_provider" in payload or "model_provider_id" in payload):
                scope["boundLogin"] = True
            # 轮次内的认证不能升级为整个会话的认证, 已冲突的旧默认值也不能继续继承
            if ("origin" in scope and defaults.get("origin") != scope["origin"]) or (
                    "auth" in scope and defaults.get("auth") != scope["auth"]):
                defaults.pop("auth", None)
                defaults.pop("account", None)
            if "account" in scope and defaults.get("account") != scope["account"]:
                defaults.pop("account", None)
            if "origin" in scope:
                defaults["origin"] = scope["origin"]
            if "model" in scope:
                defaults["model"] = scope["model"]
    last = state.get("lastRequest") or {}
    key = (turn or active) if sub != "token_count" else turn or last.get("turn", active)
    # 携带旧轮次标识的迟到回执不能继承当前轮次身份
    unmatched = turn and turn != active and (active or state.get("changedSettings"))
    scope = turns.setdefault(key, {} if unmatched else dict(defaults))
    if len(turns) > 128:
        oldest = next(k for k in turns if k not in (active, key))
        del turns[oldest]
    return key, scope


def codex_request_context(state, payload, typ, sub, include_account=False):
    key, scope = codex_turn_context(state, payload, typ, sub, include_account)
    last = state.get("lastRequest") or {}
    actual = dict(scope)
    if sub == "token_count" and key == last.get("turn"):
        actual.update(last)
    if typ == "token_usage_record" or sub == "token_count":
        apply_codex_settings(actual, payload, include_account)
    if sub == "token_count" and key == last.get("turn") and last.get("auth") == "api":
        # 同一回执不能用线程当前身份覆盖请求自身已记录的 API 模式
        actual["auth"] = "api"
    if typ == "token_usage_record":
        if scope.get("hadUsage") and scope.get("auth", "unknown") == "unknown":
            # 无请求标识的套餐回执只补最近一笔用量, 同轮的任务事件仍可归属
            scope["pending"] = [item for item in scope.get("pending", []) if len(item) == 3 and item[2] != "usage"]
        scope["hadUsage"] = True
        state["sawUsage"] = True
        last_request = {field: actual[field] for field in ("origin", "auth", "account") if field in actual}
        last_request["turn"] = key
        state["lastRequest"] = last_request
        if actual.get("auth") == "api" or actual.get("origin") != scope.get("origin"):
            scope.pop("pending", None)
    if sub == "token_count":
        state.pop("lastRequest", None)
    return key, scope, actual


class Database:
    def __init__(self, directory, writable=True):
        self.directory = directory
        if not writable:
            uri = (directory / "usage-v1.sqlite").resolve().as_uri() + "?mode=ro"
            self.connection = sqlite3.connect(uri, uri=True, timeout=2)
            if self.connection.execute("PRAGMA user_version").fetchone()[0] != 1:
                self.connection.close()
                raise ValueError("不支持的统计数据库格式")
            return
        directory.mkdir(parents=True, exist_ok=True, mode=0o700)
        self.connection = sqlite3.connect(str(directory / "usage-v1.sqlite"), timeout=2)
        if self.connection.execute("PRAGMA user_version").fetchone()[0] not in (0, 1):
            self.connection.close()
            raise ValueError("不支持的统计数据库格式")
        self.connection.execute("PRAGMA journal_mode=WAL")
        self.connection.executescript("""
            PRAGMA user_version=1;
            CREATE TABLE IF NOT EXISTS meta (key TEXT PRIMARY KEY, value TEXT NOT NULL);
            CREATE TABLE IF NOT EXISTS files (
                id TEXT PRIMARY KEY, inode TEXT NOT NULL, offset INTEGER NOT NULL,
                prefix TEXT NOT NULL, state TEXT NOT NULL);
            CREATE TABLE IF NOT EXISTS records (
                id TEXT PRIMARY KEY, day TEXT NOT NULL, revision INTEGER NOT NULL,
                payload TEXT NOT NULL);
            CREATE INDEX IF NOT EXISTS records_revision ON records(revision);
            CREATE INDEX IF NOT EXISTS records_day ON records(day);
            CREATE TABLE IF NOT EXISTS record_homes(id TEXT PRIMARY KEY, home TEXT NOT NULL, auth_fallback INTEGER NOT NULL) WITHOUT ROWID;
        """)
        self.connection.execute("INSERT OR IGNORE INTO meta VALUES ('epoch', ?)", (str(uuid.uuid4()),))
        self.connection.execute("INSERT OR IGNORE INTO meta VALUES ('revision', '0')")
        self.connection.commit()
        os.chmod(directory / "usage-v1.sqlite", 0o600)

    def get(self, key, default=None):
        row = self.connection.execute("SELECT value FROM meta WHERE key=?", (key,)).fetchone()
        return row[0] if row else default

    def set(self, key, value):
        self.connection.execute("INSERT OR REPLACE INTO meta VALUES (?, ?)", (key, str(value)))

    def put(self, record, fallback_auth=False, home_key=None):
        old = self.connection.execute("SELECT r.payload,h.home,h.auth_fallback FROM records r "
                                      "LEFT JOIN record_homes h ON h.id=r.id WHERE r.id=?", (record["id"],)).fetchone()
        previous = json.loads(old[0]) if old else None
        eligible = record.get("subscriptionEligible")
        if previous and record["kind"] == "activity" and previous["observedAt"] > record["observedAt"]:
            return
        same_event = previous and (record["kind"] != "activity" or record["observedAt"] == previous["observedAt"])
        prior_eligible = previous.get("subscriptionEligible") if previous else None
        if same_event and eligible is None and prior_eligible is not None:
            eligible = record["subscriptionEligible"] = prior_eligible
        if eligible is False:
            record.pop("accountKey", None)
        # 跨目录副本由主目录定价, 使用同一份观察的身份与计数. 同一目录显式更换角色后重新归属
        if same_event and eligible is False and prior_eligible is True and (not home_key or home_key != old[1]):
            return
        if same_event and (eligible == prior_eligible or (prior_eligible is None and eligible is True)):
            prior_fallback = bool(old[2])
            same_home = home_key and home_key == old[1]
            # 移除本目录 API 专用标记后旧推断失效, 其他目录的无凭据副本不能消除已有证据
            keep_auth = (fallback_auth and not prior_fallback) or (record["auth"] == "unknown" and not (prior_fallback and same_home))
            if previous["auth"] != "unknown" and keep_auth:
                if record["auth"] != previous["auth"] and (fallback_auth or not same_home):
                    for key in ("session", "model", "project"):
                        record[key] = previous[key]
                record["auth"] = previous["auth"]
                fallback_auth = prior_fallback
                home_key = old[1] or home_key
            for key in ("model", "project"):
                if record[key] in ("", "unknown", "未知") and previous[key] not in ("", "unknown", "未知"):
                    record[key] = previous[key]
            # 同一目录的流式响应可能多次落盘, 各计数只保留最大值
            for key in COUNTERS:
                record[key] = max(record[key], previous.get(key, 0))
            if "speed" in previous and "speed" not in record:
                record["speed"] = previous["speed"]
            has_cw1h = "cacheWrite1h" in record or "cacheWrite1h" in previous
            if record["cacheWrite"] > 0 and has_cw1h:
                record["cacheWrite1h"] = min(max(record.get("cacheWrite1h", 0), previous.get("cacheWrite1h", 0)), record["cacheWrite"])
            elif "cacheWrite1h" in record:
                record.pop("cacheWrite1h", None)
            req_in = record.get("requestInputTokens")
            prev_req_in = previous.get("requestInputTokens")
            if req_in == record["input"]:
                record["requestInputTokens"] = req_in
            elif prev_req_in == record["input"]:
                record["requestInputTokens"] = prev_req_in
            else:
                record.pop("requestInputTokens", None)
            if record["kind"] != "activity":
                record["observedAt"] = min(record["observedAt"], previous["observedAt"])
                record["day"] = previous["day"]
        if home_key and (not old or old[1:] != (home_key, int(fallback_auth))):
            self.connection.execute("INSERT OR REPLACE INTO record_homes VALUES(?,?,?)", (record["id"], home_key, int(fallback_auth)))
        if record == previous:
            return
        revision = int(self.get("revision")) + 1
        self.set("revision", revision)
        self.connection.execute("INSERT OR REPLACE INTO records VALUES (?, ?, ?, ?)",
                                (record["id"], record["day"], revision, encode(record)))

    def export(self, epoch, cursor, limit, providers=("codex", "claude", "gemini")):
        self.connection.execute("BEGIN")
        try:
            result = self._export(epoch, cursor, limit)
            result["records"] = [r for r in result["records"] if r["provider"] in providers]
            result["quotas"] = [q for q in result["quotas"] if q["provider"] in providers]
            plan = self.get("geminiPlan", "")
            if plan and "gemini" in providers:
                result["geminiPlan"] = plan
            return result
        finally:
            self.connection.rollback()

    def _export(self, epoch, cursor, limit):
        actual_epoch = self.get("epoch")
        revision = int(self.get("revision"))
        reset = epoch != actual_epoch or cursor < 0 or cursor > revision
        start = 0 if reset else cursor
        rows = self.connection.execute(
            "SELECT revision, payload FROM records WHERE revision>? ORDER BY revision LIMIT ?",
            (start, limit + 1)).fetchall()
        more = len(rows) > limit
        rows = rows[:limit]
        next_cursor = rows[-1][0] if more and rows else revision
        return {"protocol": PROTOCOL, "epoch": actual_epoch, "cursor": next_cursor,
                "reset": reset, "hasMore": more, "generatedAt": float(self.get("collectedAt", "0")),
                "records": [json.loads(row[1]) for row in rows],
                "warnings": json.loads(self.get("warnings", "[]")),
                "quotas": json.loads(self.get("quotas", "[]")),
                "scanComplete": self.get("scanComplete", "false") == "true",
                "retentionDays": RETENTION_DAYS}


class Collector:
    def __init__(self, database, codex_home, claude_home, providers, budget=20, gemini_home=None, codex_api_homes=(), additional_dirs=()):
        self.db = database
        self.codex_home = codex_home
        self.claude_home = claude_home
        self.gemini_home = gemini_home or pathlib.Path(
            os.environ.get("GEMINI_CLI_HOME", str(pathlib.Path.home() / ".gemini/antigravity-cli"))
        )
        self.providers = providers
        self.deadline = time.monotonic() + budget
        self.cutoff = dt.datetime.now(dt.timezone.utc) - dt.timedelta(days=RETENTION_DAYS)
        self.warnings = set()
        self.primary_homes = dict(codex=codex_home, claude=claude_home, gemini=self.gemini_home)
        legacy = [dict(provider="codex", path=str(home.expanduser().absolute()), isAPIOnly=True) for home in codex_api_homes]
        self.extra_homes = additional_home_paths(self.primary_homes, [*additional_dirs, *legacy])
        self.codex_api_homes = [path for path, api_only in self.extra_homes["codex"] if api_only]
        self.scan_complete = True
        self.is_extra = False
        self.home_key = None
        self.track_home_role = False
        self.quotas = {q["provider"]: q for q in json.loads(database.get("quotas", "[]"))}
        self.gemini_session_owners = {}
        self.gemini_account_spans = []
        self.gemini_known_accounts = set()
        self.gemini_meta = {}
        self.gemini_auth = "oauth"

    def emit(self, context, kind, identity, date, **values):
        if not date or date < self.cutoff:
            return
        record = dict.fromkeys(COUNTERS, 0)
        record.update({"id": digest(context["provider"], kind, identity),
                       "provider": context["provider"], "auth": context.get("auth", "unknown"),
                       "day": date.strftime("%Y-%m-%d"), "session": context.get("session", ""),
                       "model": context.get("model", "未知"), "project": context.get("project", "未知"),
                       "kind": kind, "state": "", "observedAt": date.timestamp()})
        record.update(values)
        record["subscriptionEligible"] = not self.is_extra
        if context["provider"] == "gemini" and kind == "usage" and not self.is_extra:
            account = resolve_gemini_record_account(
                record["session"],
                record["observedAt"],
                None,
                self.gemini_session_owners,
                self.gemini_account_spans,
                getattr(self, "gemini_active_account", None),
                self.gemini_known_accounts
            )
            if account and record["auth"] == "oauth":
                record["accountKey"] = account
        self.db.put(record, fallback_auth=context.get("apiFallback", False), home_key=self.home_key)
        pending = context.get("pending")
        if pending is not None and record["auth"] == "unknown":
            pending.append([record["id"], record["observedAt"], kind])
            del pending[:-64]

    def observe_quota(self, provider, windows, observed_at):
        if self.is_extra:
            return
        sanitized = []
        for name, window in windows.items():
            if not isinstance(window, dict):
                continue
            used = window.get("used_percentage", window.get("used_percent", window.get("utilization")))
            reset = window.get("resets_at")
            if isinstance(reset, str):
                parsed = timestamp(reset)
                reset = parsed.timestamp() if parsed else None
            if isinstance(used, (float, int)) and not isinstance(used, bool) and math.isfinite(used) and 0 <= used <= 100:
                label = {"five_hour": "5h", "seven_day": "7d"}.get(name, name)
                minutes = number(window.get("window_minutes", window.get("window_duration_mins")))
                if minutes and minutes % 1440 == 0:
                    label = str(minutes // 1440) + "d"
                elif minutes and minutes % 60 == 0:
                    label = str(minutes // 60) + "h"
                sanitized.append({"name": text(label, 40), "usedPercent": float(used),
                                  "resetsAt": number(reset) or None})
        if not sanitized:
            return
        observation = {"provider": provider, "observedAt": observed_at, "windows": sanitized}
        if provider == "gemini" and getattr(self, "gemini_active_account", None):
            observation["accountKey"] = self.gemini_active_account
        previous = self.quotas.get(provider, {})
        if provider == "claude":
            merged = merge_claude_quota(observation, previous, time.time())
            if merged:
                self.quotas[provider] = merged
            return
        if provider == "gemini":
            now = time.time()
            replace = prefer_quota(observation, previous, now)
        else:
            replace = observed_at >= previous.get("observedAt", 0)
        if replace:
            self.quotas[provider] = keep_expired_gemini_window(observation, previous, time.time())

    def codex_context(self, state, payload, typ, sub):
        key, scope, actual = codex_request_context(state, payload, typ, sub)
        if sub == "token_count":
            limits = payload.get("rate_limits")
            receipt = (not state.get("apiHome") and has_codex_plan(limits)
                       and actual.get("auth") != "api" and (actual.get("auth") == "oauth" or actual.get("origin") == "openai"))
            if receipt:
                for item in scope.pop("pending", []):
                    identity, at = item[:2]
                    row = self.db.connection.execute("SELECT payload FROM records WHERE id=?", (identity,)).fetchone()
                    if row:
                        record = json.loads(row[0])
                        if (record["auth"] == "unknown" and record["observedAt"] == at
                                and record.get("subscriptionEligible", True) == (not self.is_extra)):
                            record["auth"] = "oauth"
                            self.db.put(record, home_key=self.home_key)
                actual["auth"] = "oauth"
                if key and scope.get("origin") == actual.get("origin") and scope.get("auth") != "api":
                    scope["auth"] = "oauth"
            else:
                scope.pop("pending", None)
        auth = actual.get("auth", "unknown")
        fallback = auth == "unknown" and bool(state.get("apiHome"))
        return {"provider": "codex", "session": state["session"], "project": state.get("project", "未知"),
                "model": actual.get("model", "未知"), "auth": "api" if fallback else auth, "apiFallback": fallback, "speed": actual.get("speed"),
                "pending": scope.setdefault("pending", []) if not fallback and auth == "unknown" and actual.get("origin") == "openai" else None}

    def codex(self, row, state, date):
        payload = row.get("payload")
        if not isinstance(payload, dict):
            return
        typ = row.get("type")
        sub = payload.get("type")
        if (typ not in ("session_meta", "turn_context", "token_usage_record", "event_msg", "response_item")
                or (typ == "response_item" and sub not in ("function_call", "custom_tool_call"))
                or (typ == "event_msg" and sub not in ("thread_settings_applied", "task_started", "task_complete",
                                                      "turn_aborted", "token_count", "context_compacted"))):
            return
        if typ == "session_meta":
            session = digest("codex-session", payload.get("id", payload.get("session_id", state["session"])))
            if session != state["session"]:
                for key in ("sessionSettings", "turnSettings", "activeTurn", "lastRequest", "sawUsage", "changedSettings", "total", "exactUsage"):
                    state.pop(key, None)
            state["session"] = session
            state["project"] = text(pathlib.PurePath(payload.get("cwd") or "未知").name)
        context = self.codex_context(state, payload, typ, sub)
        if typ == "session_meta":
            source = payload.get("source")
            if isinstance(source, dict) and "subagent" in source:
                self.emit(context, "subagent", state["session"], date, subagents=1)
        elif typ == "turn_context":
            if payload.get("turn_id"):
                self.emit(context, "turn", digest(state["session"], payload["turn_id"]), date, turns=1)
        elif typ == "token_usage_record" and isinstance(payload.get("usage"), dict) and payload.get("response_id"):
            state["exactUsage"] = True
            self.emit_codex_usage(context, payload["response_id"], payload["usage"], date, single_request=True)
        elif typ == "event_msg" and sub == "token_count":
            info = payload.get("info")
            if isinstance(info, dict) and isinstance(info.get("total_token_usage"), dict):
                total = info["total_token_usage"]
                previous = state.get("total", {})
                if not state.get("exactUsage"):
                    fields = ("input_tokens", "output_tokens", "cached_input_tokens", "cache_write_input_tokens", "reasoning_output_tokens")
                    delta = {key: max(0, number(total.get(key)) - previous.get(key, 0)) for key in fields}
                    if number(total.get("total_tokens")) < previous.get("total_tokens", 0):
                        self.warnings.add("Codex 历史累计计数发生回退, 已避免重复累加")
                    if any(delta.values()):
                        identity = digest(state["session"], "cumulative", total)
                        self.emit_codex_usage(context, identity, delta, date)
                state["total"] = {key: max(number(value), previous.get(key, 0)) for key, value in total.items()}
            limits = payload.get("rate_limits")
            if not state.get("apiHome") and context["auth"] == "oauth" and isinstance(limits, dict) and limits.get("limit_id") in (None, "codex") and date:
                self.observe_quota("codex", {key: value for key, value in limits.items() if key in ("primary", "secondary")}, date.timestamp())
        elif typ == "event_msg" and sub in ("task_started", "task_complete", "turn_aborted"):
            turn = payload.get("turn_id")
            if sub == "task_started" and turn:
                self.emit(context, "turn", digest(state["session"], turn), date, turns=1)
            if sub == "task_complete" and turn:
                self.emit(context, "duration", digest(state["session"], turn), date, durationMs=number(payload.get("duration_ms")))
            if sub != "task_started" and turn and state.get("activeTurn") and digest("codex-value-turn", turn) != state["activeTurn"]:
                return
            self.emit(context, "activity", state["session"], date,
                      state={"task_started": "running", "task_complete": "completed", "turn_aborted": "interrupted"}[sub])
            if sub != "task_started":
                state["activeTurn"] = ""
                state["turnSettings"][""] = dict(state["sessionSettings"])
                state.pop("lastRequest", None)
        elif typ == "response_item" and sub in ("function_call", "custom_tool_call") and payload.get("call_id"):
            self.emit(context, "tool", payload["call_id"], date, tools=1)
        elif typ == "event_msg" and sub == "context_compacted":
            self.emit(context, "compaction", digest(state["session"], row.get("timestamp")), date, compactions=1)

    def emit_codex_usage(self, state, identity, usage, date, single_request=False):
        supplied = number(usage.get("input_tokens"))
        extra = {"requestInputTokens": supplied} if single_request else {}
        if single_request and state.get("speed"):
            extra["speed"] = state["speed"]
        self.emit(state, "usage", identity, date, input=supplied,
                  output=number(usage.get("output_tokens")), cacheRead=number(usage.get("cached_input_tokens")),
                  cacheWrite=number(usage.get("cache_write_input_tokens")), reasoning=number(usage.get("reasoning_output_tokens")),
                  **extra)

    def claude(self, row, state, date):
        if row.get("type") == "codexbar_signal":
            self.claude_signal(row, state, date)
            return
        session = row.get("sessionId", row.get("session_id"))
        if session:
            state["session"] = digest("claude-session", session)
        state["auth"] = claude_record_auth(row, self.is_extra)
        if isinstance(row.get("cwd"), str):
            state["project"] = text(pathlib.PurePath(row["cwd"]).name)
        typ = row.get("type")
        if date and state["auth"] == "oauth" and isinstance(row.get("rate_limits"), dict):
            self.observe_quota("claude", row["rate_limits"], date.timestamp())
        message = row.get("message")
        identity = row.get("uuid")
        if typ == "assistant" and isinstance(message, dict):
            state["model"] = text(message.get("model")) or state.get("model", "未知")
            usage = message.get("usage")
            if isinstance(usage, dict) and message.get("id"):
                cw_total = number(usage.get("cache_creation_input_tokens"))
                cache_detail = usage.get("cache_creation")
                has_detail = isinstance(cache_detail, dict) and (
                    "ephemeral_5m_input_tokens" in cache_detail or "ephemeral_1h_input_tokens" in cache_detail
                )
                cw_1h = number(cache_detail.get("ephemeral_1h_input_tokens")) if has_detail else 0
                extra = {"cacheWrite1h": min(cw_1h, cw_total)} if cw_total > 0 and has_detail else {}
                if usage.get("speed") in ("fast", "standard"):
                    extra["speed"] = usage["speed"]
                self.emit(state, "usage", message["id"], date,
                          input=number(usage.get("input_tokens")), output=number(usage.get("output_tokens")),
                          cacheRead=number(usage.get("cache_read_input_tokens")), cacheWrite=cw_total, **extra)
            content = message.get("content")
            if isinstance(content, list):
                for item in content:
                    if isinstance(item, dict) and item.get("type") == "tool_use" and item.get("id"):
                        self.emit(state, "tool", item["id"], date, tools=1)
        elif typ == "user" and isinstance(message, dict) and identity and not row.get("isMeta"):
            content = message.get("content")
            tool_result = isinstance(content, list) and any(isinstance(c, dict) and c.get("type") == "tool_result" for c in content)
            if not tool_result:
                self.emit(state, "turn", identity, date, turns=1)
        elif typ == "system" and row.get("subtype") == "compact_boundary" and identity:
            self.emit(state, "compaction", identity, date, compactions=1)
        elif typ == "system" and row.get("subtype") == "turn_duration" and identity:
            self.emit(state, "duration", identity, date, durationMs=number(row.get("durationMs")))
        if row.get("isSidechain") and date:
            self.emit(state, "subagent", state["file"], date, subagents=1)

    def claude_signal(self, row, state, date):
        session = row.get("session", "")
        if not isinstance(session, str) or len(session) != 64 or not date:
            return
        state.update(session=session, auth=claude_record_auth(row, self.is_extra), project=text(row.get("project")) or "未知",
                     model=text(row.get("model")) or "未知")
        event = row.get("event")
        states = {"UserPromptSubmit": "running", "PreToolUse": "running", "PostToolUse": "running",
                  "PermissionRequest": "waiting", "Stop": "completed", "SessionEnd": "closed"}
        if event in states:
            self.emit(state, "activity", session, date, state=states[event])
        if event == "PermissionRequest" and isinstance(row.get("id"), str):
            self.emit(state, "permission", row["id"], date, permissions=1)
        if event == "statusline" and state["auth"] == "oauth" and isinstance(row.get("rateLimits"), dict):
            # 回放旧状态栏日志时, 不能把另一个空闲终端的定时重绘当成清零后的新用量
            seen = state.setdefault("quotaFingerprints", {})
            fingerprint = digest(row["rateLimits"])
            if seen.get(session) != fingerprint:
                seen[session] = fingerprint
                if len(seen) > 256:
                    del seen[next(iter(seen))]
                self.observe_quota("claude", row["rateLimits"], date.timestamp())

    def gemini(self, row, state, date):
        if row.get("type") == "codexbar_signal":
            self.gemini_signal(row, state, date)
            return
        cid = state.get("cid", "")
        meta = self.gemini_meta.get(cid, {})
        if cid:
            state["session"] = digest("gemini-session", cid)
        recorded_auth = logged_auth(row.get("auth")) or logged_auth(row.get("auth_mode"))
        state["auth"] = recorded_auth or self.gemini_auth
        if state["auth"] == "unknown" and self.gemini_session_owners.get(state["session"]):
            state["auth"] = "oauth"
        if meta.get("project"):
            state["project"] = meta["project"]
        if meta.get("subagent") and not state.get("subagentEmitted") and date:
            state["subagentEmitted"] = True
            self.emit(state, "subagent", state["session"], date, subagents=1)
        typ = row.get("type")
        step = number(row.get("step_index"))
        if typ == "USER_INPUT":
            content = row.get("content")
            if isinstance(content, str) and "<USER_SETTINGS_CHANGE>" in content and "Model Selection" in content:
                matched = GEMINI_SWITCH_RE.search(content)
                if matched:
                    state["model"] = text(matched.group(2).strip(), 120) or state.get("model", "未知")
            if row.get("source") == "USER_EXPLICIT" and date:
                self.emit(state, "turn", [cid or state["session"], step], date, turns=1)
                state["turnStep"] = step
                state["turnStart"] = date.timestamp()
        elif typ == "PLANNER_RESPONSE":
            model = text(row.get("model"), 120) or state.get("model", "未知")
            state["model"] = model
            in_t = number(row.get("input_tokens"))
            cr_t = number(row.get("cache_read_tokens"))
            cw_t = number(row.get("cache_creation_tokens"))
            out_t = number(row.get("output_tokens"))
            if date and (in_t or cr_t or cw_t or out_t):
                self.emit(state, "usage", [cid or state["session"], step], date,
                          input=in_t, output=out_t, cacheRead=cr_t, cacheWrite=cw_t)
            tool_calls = row.get("tool_calls")
            if date and isinstance(tool_calls, list):
                for idx, item in enumerate(tool_calls[:200]):
                    call_id = item.get("id") if isinstance(item, dict) and isinstance(item.get("id"), str) and item.get("id") else idx
                    self.emit(state, "tool", [cid or state["session"], step, call_id], date, tools=1)
            started = state.get("turnStart")
            if date and isinstance(started, (int, float)) and date.timestamp() >= started:
                duration_ms = int((date.timestamp() - started) * 1000)
                if 0 < duration_ms <= 86400 * 1000:
                    self.emit(state, "duration", [cid or state["session"], state.get("turnStep", 0)], date, durationMs=duration_ms)
        elif typ == "CHECKPOINT" and date:
            self.emit(state, "compaction", [cid or state["session"], step], date, compactions=1)
            in_t = number(row.get("input_tokens"))
            cr_t = number(row.get("cache_read_tokens"))
            cw_t = number(row.get("cache_creation_tokens"))
            out_t = number(row.get("output_tokens"))
            if in_t or cr_t or cw_t or out_t:
                self.emit(state, "usage", [cid or state["session"], "checkpoint", step], date,
                          input=in_t, output=out_t, cacheRead=cr_t, cacheWrite=cw_t)

    def gemini_signal(self, row, state, date):
        session = row.get("session", "")
        if not isinstance(session, str) or len(session) != 64 or not date:
            return
        auth = row.get("auth") if row.get("auth") in ("oauth", "api") else self.gemini_auth
        state.update(session=session, auth=auth, project=text(row.get("project")) or "未知",
                     model=text(row.get("model")) or "未知")
        sig_account = row.get("account")
        active_acc = getattr(self, "gemini_active_account", None)
        is_foreign_account = (
            bool(active_acc)
            and isinstance(sig_account, str)
            and len(sig_account) == 64
            and sig_account != active_acc
        )
        plan = text(row.get("planTier"), 40)
        if plan and auth == "oauth" and not self.is_extra and not is_foreign_account:
            self.db.set("geminiPlan", plan)
        activity_state = row.get("activityState")
        if activity_state in ("running", "waiting", "completed", "ended"):
            self.emit(state, "activity", session, date, state=activity_state)
        if auth == "oauth" and not is_foreign_account and (not active_acc or sig_account == active_acc) and row.get("event") == "statusline" and isinstance(row.get("rateLimits"), dict):
            self.observe_quota("gemini", row["rateLimits"], date.timestamp())

    def scan_file(self, path, provider, cid="", api_home=False):
        identity = digest(str(path))
        # 新采集器回读保留期内的原始证据, 文件匿名会话仍使用原路径摘要
        checkpoint = digest("codex-usage-auth-v1", str(path), api_home) if provider == "codex" else identity
        if self.track_home_role:
            checkpoint = digest("usage-home-role-v1", provider, str(path))
        role = "api" if api_home else "extra" if self.is_extra else "primary"
        stat = None
        inode = ""
        try:
            stat = path.lstat()
            if not S_ISREG(stat.st_mode) or (provider == "codex" and stat.st_mtime < self.cutoff.timestamp()):
                return
            saved = self.db.connection.execute("SELECT inode, offset, prefix, state FROM files WHERE id=?", (checkpoint,)).fetchone()
            inode = str(stat.st_dev) + ":" + str(stat.st_ino)
            previous_state = json.loads(saved[3]) if saved else {}
            if self.track_home_role and previous_state.get("homeRole") != role:
                saved = None
                previous_state = {}
            needs_cw1h = (
                provider == "claude" and not cid and path.parent.name != "signals"
                and (not previous_state.get("cw1hScanned") or previous_state.get("cw1hEvidenceVersion", 0) < 2)
                and stat.st_mtime >= self.cutoff.timestamp()
            )
            needs_req_input = (
                provider == "codex"
                and not previous_state.get("reqInputScanned")
                and stat.st_mtime >= self.cutoff.timestamp()
            )
            needs_rescan = needs_cw1h or needs_req_input
            if saved and not needs_rescan and saved[0] == inode and saved[1] == stat.st_size and previous_state.get("mtimeNs") == stat.st_mtime_ns:
                return
            with path.open("rb") as stream:
                prefix = hashlib.sha256(stream.read(min(256, saved[1] if saved else 256))).hexdigest()
                continuing = not needs_rescan and saved and saved[0] == inode and saved[1] < stat.st_size and saved[2] == prefix
                offset = saved[1] if continuing else 0
                state = previous_state if continuing else {"provider": provider, "session": identity, "file": digest(provider, path.stem), "model": "未知"}
                if self.track_home_role:
                    state["homeRole"] = role
                if api_home:
                    state["apiHome"] = True
                if cid:
                    state["cid"] = cid
                stream.seek(offset)
                hit_stale_io_error = False
                while time.monotonic() < self.deadline:
                    position = stream.tell()
                    try:
                        line = stream.readline(MAX_LINE + 1)
                    except OSError:
                        if time.time() - stat.st_mtime < 600:
                            stream.seek(position)
                            self.warnings.add("部分日志文件无法读取, 下次刷新重试")
                        else:
                            hit_stale_io_error = True
                        break
                    if not line:
                        break
                    if state.get("discardOversize") or len(line) > MAX_LINE:
                        if len(line) > MAX_LINE:
                            self.warnings.add("部分超大日志行已跳过")
                        state["discardOversize"] = not line.endswith(b"\n")
                        continue
                    if not line.endswith(b"\n"):
                        stream.seek(position)
                        break
                    try:
                        row = json.loads(line)
                        if not isinstance(row, dict):
                            continue
                        date = timestamp(row.get("timestamp") or row.get("created_at"))
                        if provider == "codex":
                            self.codex(row, state, date)
                        elif provider == "claude":
                            self.claude(row, state, date)
                        else:
                            self.gemini(row, state, date)
                    except (ValueError, TypeError, AttributeError, OverflowError):
                        self.warnings.add("部分日志记录无法解析, 未计入统计")
                offset = stat.st_size if hit_stale_io_error else stream.tell()
                if time.monotonic() >= self.deadline and offset < stat.st_size:
                    self.scan_complete = False
                if provider == "claude":
                    state["cw1hScanned"] = True
                    state["cw1hEvidenceVersion"] = 2
                elif provider == "codex":
                    state["reqInputScanned"] = True
                state["mtimeNs"] = stat.st_mtime_ns
                try:
                    stream.seek(0)
                    prefix = hashlib.sha256(stream.read(min(256, offset))).hexdigest()
                except OSError:
                    pass
                self.db.connection.execute("INSERT OR REPLACE INTO files VALUES (?, ?, ?, ?, ?)",
                                           (checkpoint, inode, offset, prefix, encode(state)))
        except (OSError, ValueError) as exc:
            if stat is not None and isinstance(exc, OSError) and time.time() - stat.st_mtime >= 600:
                fallback_state = {"provider": provider, "session": identity, "file": digest(provider, path.stem),
                                  "model": "未知", "mtimeNs": stat.st_mtime_ns}
                if provider == "claude":
                    fallback_state["cw1hScanned"] = True
                    fallback_state["cw1hEvidenceVersion"] = 2
                elif provider == "codex":
                    fallback_state["reqInputScanned"] = True
                if self.track_home_role:
                    fallback_state["homeRole"] = role
                self.db.connection.execute("INSERT OR REPLACE INTO files VALUES (?, ?, ?, ?, ?)",
                                           (checkpoint, inode, stat.st_size, "", encode(fallback_state)))
            else:
                self.warnings.add("部分日志文件无法读取, 下次刷新重试")

    def scan_root(self, root, provider, api_home=False):
        if not root.is_dir() or root.is_symlink():
            return
        if self.track_home_role:
            cursor_key = "usageHomeWalk." + digest(provider, str(root), self.is_extra, api_home)
        elif provider == "codex":
            cursor_key = "codexAuthWalk." + digest(str(root), api_home)
        elif provider == "claude" and root.name != "signals":
            cursor_key = "claudeEvidenceWalk." + digest(str(root), self.is_extra)
        else:
            cursor_key = None
        start = int(self.db.get(cursor_key, "0")) if cursor_key else 0
        index = 0

        def directory_error(error):
            self.warnings.add("部分日志目录无法访问, 统计可能不完整")

        def pause():
            if cursor_key and index >= start:
                self.db.set(cursor_key, index)
            self.scan_complete = False
            self.warnings.add("首次或增量扫描尚未完成, 下次刷新继续")

        for directory, directories, files in os.walk(root, followlinks=False, onerror=directory_error):
            if index >= start and time.monotonic() >= self.deadline:
                pause()
                return
            directories[:] = sorted((d for d in directories if not pathlib.Path(directory, d).is_symlink()), reverse=True)
            for name in sorted(files, reverse=True):
                if not name.endswith(".jsonl"):
                    continue
                if index >= start:
                    if time.monotonic() >= self.deadline:
                        pause()
                        return
                    self.scan_file(pathlib.Path(directory, name), provider, api_home=api_home)
                    if time.monotonic() >= self.deadline:
                        pause()
                        return
                index += 1
        if start:
            self.db.set(cursor_key, 0)

    def collect_home(self, provider, home, api_only):
        if not self.is_extra:
            key = "primaryHome." + provider
            previous = self.db.get(key)
            if previous != self.home_key:
                if previous is not None:
                    self.quotas.pop(provider, None)
                    if provider == "gemini":
                        self.db.set("geminiPlan", "")
                self.db.set(key, self.home_key)
        if provider == "codex":
            directories = (home / "sessions", home / "archived_sessions")
        elif provider == "claude":
            directories = (home / "codexbar-usage/signals", home / "projects")
            if not self.is_extra:
                self.read_claude_quota_cache()
        else:
            self.gemini_meta = load_gemini_metadata(home)
            self.gemini_auth = gemini_authentication_type(home, legacy_default=not self.is_extra)
            if self.is_extra:
                # 附加目录只核对会话自己的账号线索, 不使用主目录的套餐时间线推断归属
                _, _, self.gemini_session_owners, _ = load_gemini_account_context(home, self.gemini_meta, session_evidence_only=True)
            else:
                if self.gemini_auth == "unknown":
                    self.gemini_auth = "oauth"
                self.gemini_account_spans = []
                self.gemini_active_account, _, self.gemini_session_owners, self.gemini_known_accounts = load_gemini_account_context(
                    home, self.gemini_meta, self.db.directory / GeminiValuationLedger.filename, spans_out=self.gemini_account_spans
                )
                if self.db.get("geminiActiveAccount") != (self.gemini_active_account or ""):
                    self.quotas.pop("gemini", None)
                    self.db.set("geminiPlan", "")
                self.db.set("geminiActiveAccount", self.gemini_active_account or "")
                self.backfill_gemini_owners()
            directories = (home / "codexbar-usage/signals", home / "brain")
        roots = [root for root in directories if root.is_dir() and not root.is_symlink() and (root.parent == home or not root.parent.is_symlink())]
        if not roots:
            name = {"codex": "Codex", "claude": "Claude", "gemini": "Gemini (agy)"}[provider]
            self.warnings.add(f"未找到 {name} 会话目录, 请检查来源路径")
            return
        deadline = self.deadline
        try:
            for index, root in enumerate(roots):
                now = time.monotonic()
                self.deadline = now + max(0, deadline - now) / (len(roots) - index)
                if provider == "gemini" and root.name == "brain":
                    self.collect_gemini_brains(root)
                else:
                    self.scan_root(root, provider, api_home=api_only)
            if provider == "claude" and not self.is_extra:
                live = read_claude_live_quota(home)
                if live:
                    quota = merge_claude_quota(live, self.quotas.get("claude"), time.time(), live=True)
                    if quota:
                        self.quotas["claude"] = quota
        finally:
            self.deadline = deadline

    def collect(self):
        profiles = []
        for provider in self.providers:
            profiles.append((provider, self.primary_homes[provider], False, False))
            profiles.extend((provider, path, api_only, True) for path, api_only in self.extra_homes[provider])
        deadline = self.deadline
        try:
            self.db.connection.execute("BEGIN IMMEDIATE")
            tracked = set()
            for provider in self.providers:
                key = "additionalHomeTracking." + provider
                if self.extra_homes[provider] and not self.db.get(key):
                    self.db.set(key, "1")
                if self.db.get(key):
                    tracked.add(provider)
            scan_end = deadline - (min(0.25, max(0, deadline - time.monotonic()) / 10) if "codex" in self.providers else 0)
            for index, (provider, home, api_only, extra) in enumerate(profiles):
                now = time.monotonic()
                if now >= scan_end:
                    self.scan_complete = False
                    break
                self.deadline = now + (scan_end - now) / (len(profiles) - index)
                self.is_extra = extra
                self.track_home_role = provider in tracked
                try:
                    self.home_key = digest("usage-home", provider, str(home.resolve()))
                    self.collect_home(provider, home, api_only)
                except (OSError, ValueError, RuntimeError):
                    self.scan_complete = False
                    self.warnings.add("部分日志目录无法访问, 统计可能不完整")
                finally:
                    self.home_key = None
                    self.is_extra = False
                    self.track_home_role = False
                    self.deadline = deadline
            if "codex" in self.providers and sys.platform != "win32":
                self.read_shared_codex_events()
            expired = self.db.connection.execute("DELETE FROM records WHERE day<?", (self.cutoff.strftime("%Y-%m-%d"),))
            if expired.rowcount:
                self.db.connection.execute("DELETE FROM record_homes WHERE id NOT IN (SELECT id FROM records)")
            self.db.set("warnings", encode(sorted(self.warnings)))
            self.db.set("quotas", encode(list(self.quotas.values())))
            self.db.set("scanComplete", "true" if self.scan_complete else "false")
            self.db.set("collectedAt", time.time())
            self.db.connection.commit()
            for provider in self.providers:
                signals = self.primary_homes[provider] / "codexbar-usage/signals"
                if provider in ("claude", "gemini") and signals.is_dir() and not signals.is_symlink() and not signals.parent.is_symlink():
                    for path in signals.glob("????-??-??.jsonl"):
                        if path.stem < self.cutoff.strftime("%Y-%m-%d") and not path.is_symlink():
                            path.unlink(missing_ok=True)
        except Exception:
            self.db.connection.rollback()
            raise

    def backfill_gemini_owners(self):
        # 使用普通用量账本原有的请求 ID 和增量游标, 已同步过的历史请求也可以补上账号
        closed_spans = [[round(s, 3), round(e, 3), acc] for s, e, acc in self.gemini_account_spans[:-1]]
        tail_span = None
        if self.gemini_account_spans:
            last_s, last_e, last_acc = self.gemini_account_spans[-1]
            tail_span = [
                round(last_s, 3),
                int(last_e // 86400),
                last_acc,
                self.gemini_active_account == last_acc,
                len(self.gemini_known_accounts) == 1
            ]
        fingerprint = digest("v2", sorted(self.gemini_session_owners.items()), closed_spans, tail_span)
        previous = json.loads(self.db.get("geminiOwnerBackfill", "{}"))
        cursor = previous.get("cursor", "") if previous.get("fingerprint") == fingerprint else ""
        if cursor is None:
            return
        cutoff = (dt.datetime.now(dt.timezone.utc) - dt.timedelta(days=70)).date().isoformat()
        deadline = min(self.deadline, time.monotonic() + 1)
        while time.monotonic() < deadline:
            rows = self.db.connection.execute("SELECT r.id,r.payload FROM records r LEFT JOIN record_homes h ON h.id=r.id "
                                              "WHERE r.id>? AND r.day>=? AND r.payload LIKE ? AND (h.home IS NULL OR h.home=?) "
                                              "ORDER BY r.id LIMIT 256",
                                              (cursor, cutoff, '%"provider":"gemini"%', self.home_key)).fetchall()
            for cursor, raw in rows:
                record = json.loads(raw)
                if record["kind"] != "usage" or record["auth"] != "oauth" or record.get("subscriptionEligible") is False:
                    continue
                account = resolve_gemini_record_account(
                    record["session"],
                    record.get("observedAt", 0),
                    record.get("accountKey"),
                    self.gemini_session_owners,
                    self.gemini_account_spans,
                    self.gemini_active_account,
                    self.gemini_known_accounts
                )
                if (account or None) != record.get("accountKey"):
                    record.pop("accountKey", None)
                    if account:
                        record["accountKey"] = account
                    self.db.put(record, home_key=self.home_key)
            if len(rows) < 256:
                cursor = None
                break
        self.db.set("geminiOwnerBackfill", encode(dict(fingerprint=fingerprint, cursor=cursor)))
        if cursor is not None:
            self.scan_complete = False

    def collect_gemini_brains(self, brain_root):
        if not brain_root.is_dir() or brain_root.is_symlink():
            return
        try:
            entries = [e for e in os.scandir(brain_root) if e.is_dir(follow_symlinks=False)]
        except OSError:
            self.warnings.add("部分日志目录无法访问, 统计可能不完整")
            return
        entries.sort(key=lambda e: e.name, reverse=True)
        cursor_key = "geminiBrainWalk." + self.home_key if self.track_home_role else None
        start = int(self.db.get(cursor_key, "0")) if cursor_key else 0
        for index in range(start, len(entries)):
            if time.monotonic() >= self.deadline:
                if cursor_key:
                    self.db.set(cursor_key, index)
                self.scan_complete = False
                self.warnings.add("首次或增量扫描尚未完成, 下次刷新继续")
                return
            entry = entries[index]
            sys_dir = pathlib.Path(entry.path) / ".system_generated"
            logs_dir = sys_dir / "logs"
            transcript = logs_dir / "transcript.jsonl"
            if sys_dir.is_symlink() or logs_dir.is_symlink() or not transcript.exists() or transcript.is_symlink():
                continue
            self.scan_file(transcript, "gemini", cid=entry.name)
            if cursor_key and time.monotonic() >= self.deadline:
                self.db.set(cursor_key, index)
                self.scan_complete = False
                return
        if start:
            self.db.set(cursor_key, 0)

    def read_shared_codex_events(self, directory=None):
        root = directory or pathlib.Path.home() / ".local/state/codexbar-shared-codex"
        path = root / "shared-activity-v1.sqlite"
        if not path.exists() or path.is_symlink() or root.is_symlink():
            return
        connection = None
        try:
            if path.stat().st_uid != os.geteuid():
                return
            connection = sqlite3.connect(path.resolve().as_uri() + "?mode=ro", uri=True, timeout=0.3)
            connection.execute("PRAGMA query_only=ON")
            connection.execute("PRAGMA trusted_schema=OFF")
            if not connection.execute("SELECT 1 FROM sqlite_master WHERE type='table' AND name='history_meta'").fetchone():
                return
            metadata = dict(connection.execute("SELECT key,value FROM history_meta"))
            home_key = metadata.get("codexHomeKey")
            homes = {digest("codex-home", str(home)): (home, False, api_only) for home, api_only in self.extra_homes["codex"]}
            primary = self.codex_home.resolve()
            homes[digest("codex-home", str(primary))] = (primary, True, False)
            if home_key not in homes:
                return
            home, eligible, api_home = homes[home_key]
            epoch = metadata.get("epoch")
            if not isinstance(epoch, str) or not re.fullmatch("[0-9a-f]{32}", epoch):
                raise ValueError("共享事件来源标识无效")
            if not eligible or self.db.get("additionalHomeTracking.codex"):
                key = "sharedCodexEvents.scoped." + home_key
            else:
                key = "sharedCodexEvents.cursor"
            previous = json.loads(self.db.get(key, "{}"))
            role = "api" if api_home else "primary" if eligible else "extra"
            cursor = previous.get("cursor", 0) if previous.get("epoch") == epoch and previous.get("role", "primary") == role else 0
            if type(cursor) is not int or cursor < 0:
                cursor = 0
            # 事件只补日志缺少的审批和中断, 不重复导入 Token 工具或轮次
            rows = connection.execute("SELECT sequence,payload FROM events WHERE sequence>? AND observed>=? ORDER BY sequence LIMIT 1001",
                                      (cursor, self.cutoff.timestamp())).fetchall()
            for sequence, payload in rows[:1000]:
                if time.monotonic() >= self.deadline:
                    self.scan_complete = False
                    break
                if len(payload) > 4096:
                    raise ValueError("共享事件记录过大")
                value = json.loads(payload)
                record = self.shared_codex_record(value)
                if record is None:
                    raise ValueError("共享事件记录无效")
                record["subscriptionEligible"] = eligible
                if api_home:
                    record["auth"] = "api"
                self.db.put(record, fallback_auth=api_home, home_key=digest("usage-home", "codex", str(home)))
                cursor = sequence
            if len(rows) > 1000:
                self.scan_complete = False
            self.db.set(key, encode(dict(epoch=epoch, cursor=cursor, role=role)))
        except (OSError, sqlite3.Error, ValueError, TypeError, AttributeError):
            self.scan_complete = False
            self.warnings.add("共享 Codex 事件暂时无法读取, 原有日志统计已保留")
        finally:
            if connection is not None:
                connection.close()

    @staticmethod
    def shared_codex_record(value):
        if not isinstance(value, dict) or value.get("kind") not in ("sharedPermission", "sharedInterrupt"):
            return None
        if value.get("provider") != "codex" or value.get("auth") != "unknown":
            return None
        if any(not isinstance(value.get(key), str) or not re.fullmatch("[0-9a-f]{64}", value[key]) for key in ("id", "session")):
            return None
        at = value.get("observedAt")
        if isinstance(at, bool) or not isinstance(at, (int, float)) or not math.isfinite(at) or not 0 < at <= time.time() + 60:
            return None
        day = dt.datetime.fromtimestamp(at, dt.timezone.utc).strftime("%Y-%m-%d")
        if value.get("day") != day or not re.fullmatch("20[0-9]{2}-[01][0-9]-[0-3][0-9]", day):
            return None
        permission = value["kind"] == "sharedPermission"
        expected = {field: int(permission and field == "permissions") for field in COUNTERS}
        if any(type(value.get(field)) is not int or value[field] != count for field, count in expected.items()):
            return None
        if value.get("state") != ("" if permission else "interrupted"):
            return None
        if any(not isinstance(value.get(key), str) or len(value[key]) > 120 for key in ("model", "project")):
            return None
        return {**expected, **{key: value[key] for key in ("id", "provider", "auth", "day", "session", "kind", "state", "observedAt")},
                "model": text(value["model"]), "project": text(value["project"])}

    def read_claude_quota_cache(self):
        previous = self.quotas.get("claude")
        # 旧接口缓存没有短窗截止时间, 不再把它留在增量导出的当前额度里
        if previous and any(w["name"] == "5h" and not w.get("resetsAt") for w in previous["windows"]):
            self.quotas.pop("claude", None)
            previous = None
        if (self.claude_home / "codexbar-usage/installation.json").is_file():
            return
        cache = native_claude_cache(self.claude_home)
        now = time.time()
        snapshot = clean_claude_snapshot(cache.get("quota"), now)
        quota = claude_snapshot_quota(snapshot)
        if quota:
            if previous and previous["observedAt"] < snapshot.get("cleared_at", 0):
                previous = None
            self.quotas["claude"] = merge_claude_quota(quota, previous, now)


class ValuationLedger:
    """独立保存周限证据, 不改变旧统计库和旧导出协议"""

    def __init__(self, directory, home, budget, filename="valuation-v1.sqlite", read_only=False):
        if not read_only:
            directory.mkdir(parents=True, exist_ok=True, mode=0o700)
        self.connection = sqlite3.connect((directory / filename).resolve().as_uri() + "?mode=ro", uri=True, timeout=2) if read_only else sqlite3.connect(str(directory / filename), timeout=2)
        version = self.connection.execute("PRAGMA user_version").fetchone()[0]
        if version not in (0, 1):
            raise ValueError("不支持的价值统计缓存")
        if not read_only:
            self.connection.executescript("""
            PRAGMA user_version=1;
            CREATE TABLE IF NOT EXISTS files (path TEXT PRIMARY KEY,inode TEXT,offset INTEGER,state TEXT);
            CREATE TABLE IF NOT EXISTS samples (id TEXT PRIMARY KEY,session TEXT,reset REAL,at REAL,used REAL);
            CREATE INDEX IF NOT EXISTS samples_reset ON samples(reset,at);
        """)
        self.home = home
        self.deadline = time.monotonic() + budget
        self.complete = True
        self.cutoff = time.time() - RETENTION_DAYS * 86400

    @staticmethod
    def subscription_record_context(state, payload, typ, sub):
        binding = state.setdefault("requestLogin", {})
        if binding.get("session") != state.get("session"):
            binding.clear()
            binding["session"] = state.get("session")
        key, scope, actual = codex_request_context(binding, payload, typ, sub, include_account=True)
        mode = actual.get("auth")
        confirmed_api = mode == "api"
        if mode not in ("api", "oauth") and actual.get("origin") not in (None, "openai", "unknown"):
            mode = "api"
        current = key == binding.get("activeTurn", "")
        selected = dict(state)
        if not current or mode is not None:
            selected.pop("confirmedOauth", None)
            if not current or mode != "oauth":
                selected.pop("confirmedAccount", None)
            selected["auth"] = mode or "unknown"
            selected["provider"] = actual.get("origin") or (state.get("provider", "unknown") if current else "unknown")
        if not current or mode == "api":
            selected.pop("account", None)
        if actual.get("account"):
            selected["account"] = actual["account"]
        selected["confirmedApi"] = confirmed_api
        return key, scope, current, selected

    def observe(self, row, state):
        payload = row.get("payload")
        date = timestamp(row.get("timestamp"))
        if not isinstance(payload, dict) or not date:
            return
        at = date.timestamp()
        if at > time.time() + 60:
            return
        typ = row.get("type")
        if typ == "session_meta":
            session = digest("codex-session", payload.get("id", payload.get("session_id", state["session"])))
            if state["session"] != session:
                state.clear()
                state["session"] = session
        sub = payload.get("type")
        if typ not in ("session_meta", "turn_context", "token_usage_record") and sub not in ("thread_settings_applied", "token_count"):
            return
        settings = payload.get("thread_settings", {}) if sub == "thread_settings_applied" else payload
        if isinstance(settings, dict) and (typ in ("session_meta", "turn_context") or sub == "thread_settings_applied"):
            provider = codex_provider_origin(settings)
            if provider and provider != state.get("provider"):
                state["provider"] = provider
                state.pop("auth", None)
                state.pop("account", None)
            if "auth_mode" in settings:
                state["auth"] = codex_login_mode(settings["auth_mode"])
            account = settings.get("account_id")
            if isinstance(account, str) and account:
                state["account"] = digest("codex-account", account)
        _, _, _, selected = self.subscription_record_context(state, payload, typ, sub)
        if typ != "event_msg" or sub != "token_count" or at < self.cutoff:
            return
        limits = payload.get("rate_limits")
        if not isinstance(limits, dict) or limits.get("limit_id") not in (None, "codex"):
            return
        api = selected.get("auth") == "api"
        if not api and selected.get("auth") != "oauth" and selected.get("provider") != "openai":
            return
        for key in ("primary", "secondary"):
            window = limits.get(key)
            if not isinstance(window, dict) or number(window.get("window_minutes", window.get("window_duration_mins"))) != 10080:
                continue
            reset = number(window.get("resets_at"))
            used = window.get("used_percent", window.get("used_percentage"))
            if not reset or not isinstance(used, (int, float)) or isinstance(used, bool) or not 0 <= used <= 100:
                continue
            if not at - 60 <= reset <= at + 8 * 86400:
                continue
            identity = digest(state["session"], at, reset, used)
            if api:
                if selected["confirmedApi"]:
                    self.connection.execute("DELETE FROM samples WHERE id=?", (identity,))
            else:
                self.record_sample(identity, selected, reset, at, used, limits)

    def record_sample(self, identity, state, reset, at, used, limits):
        self.connection.execute("INSERT OR IGNORE INTO samples VALUES(?,?,?,?,?)", (identity, state["session"], reset, at, used))

    def scan(self):
        try:
            self.connection.execute("BEGIN IMMEDIATE")
            for root in [self.home / "sessions", self.home / "archived_sessions"]:
                if not root.is_dir() or root.is_symlink():
                    continue
                for directory, dirs, files in os.walk(root, followlinks=False):
                    dirs[:] = sorted([d for d in dirs if not pathlib.Path(directory, d).is_symlink()], reverse=True)
                    for name in sorted(files, reverse=True):
                        if time.monotonic() >= self.deadline:
                            self.complete = False
                            break
                        if name.endswith(".jsonl"):
                            self.scan_file(pathlib.Path(directory, name))
            self.connection.execute("DELETE FROM samples WHERE at<?", (self.cutoff,))
            self.connection.commit()
        except Exception:
            self.connection.rollback()
            raise

    @staticmethod
    def file_key(path):
        return digest("quota-history-turn-auth-v1", str(path))

    def scan_file(self, path):
        try:
            if path.is_symlink():
                return
            stat = path.stat()
            inode = str(stat.st_dev) + ":" + str(stat.st_ino)
            key = self.file_key(path)
            saved = self.connection.execute("SELECT inode,offset,state FROM files WHERE path=?", (key,)).fetchone()
            previous = json.loads(saved[2]) if saved else {}
            if saved and saved[0] == inode and saved[1] == stat.st_size and previous.get("mtime") == stat.st_mtime_ns and previous.get("prefix"):
                return
            with path.open("rb") as stream:
                prefix = hashlib.sha256(stream.read(min(256, saved[1] if saved else 256))).hexdigest()
                continuing = saved and saved[0] == inode and saved[1] < stat.st_size and previous.get("prefix") == prefix
                offset = saved[1] if continuing else 0
                state = previous if continuing else {"session": digest(str(path))}
                stream.seek(offset)
                while time.monotonic() < self.deadline:
                    position = stream.tell()
                    line = stream.readline(MAX_LINE + 1)
                    if not line:
                        break
                    if len(line) > MAX_LINE:
                        while line and not line.endswith(b"\n") and time.monotonic() < self.deadline:
                            line = stream.readline(MAX_LINE + 1)
                        if not line or not line.endswith(b"\n"):
                            stream.seek(position)
                            self.complete = False
                            break
                        continue
                    if not line.endswith(b"\n"):
                        stream.seek(position)
                        break
                    try:
                        row = json.loads(line)
                        if isinstance(row, dict):
                            self.observe(row, state)
                    except (ValueError, AttributeError, TypeError, OverflowError):
                        continue
                if stream.tell() < stat.st_size:
                    self.complete = False
                offset = stream.tell()
                state["mtime"] = stat.st_mtime_ns
                stream.seek(0)
                state["prefix"] = hashlib.sha256(stream.read(min(256, offset))).hexdigest()
                self.connection.execute("INSERT OR REPLACE INTO files VALUES(?,?,?,?)", (key, inode, offset, encode(state)))
        except OSError:
            self.complete = False

    @staticmethod
    def without_transient_declines(rows, tolerance=1, recovery_window=120):
        kept = []
        index = 0
        while index < len(rows):
            current = rows[index]
            if not kept or current[3] + tolerance >= kept[-1][3]:
                kept.append(current)
                index += 1
                continue
            # 同一窗口的旧回执只有在短时间内恢复到原值后才排除
            # 固定首个低值的时间, 后续低值不能延长恢复期限
            previous_used = kept[-1][3]
            deadline = current[2] + recovery_window
            recovery = index + 1
            while recovery < len(rows) and rows[recovery][2] <= deadline and rows[recovery][3] < previous_used:
                recovery += 1
            if recovery < len(rows) and rows[recovery][2] <= deadline and rows[recovery][3] >= previous_used:
                index = recovery
                continue
            # 任何无法确认恢复的下降都保留完整证据, 不用最大值掩盖
            return rows, True
        return kept, False

    @classmethod
    def build_windows(cls, rows, decline_filter=None, preserve_resets=False):
        groups = []
        for row in rows:
            if not groups or abs(groups[-1][0][1] - row[1]) > 2:
                groups.append([])
            groups[-1].append(row)
        windows = []
        checker = decline_filter or cls.without_transient_declines
        for group in groups:
            group.sort(key=lambda row: (row[2], row[3]))
            # 必须在日内首尾压缩前判断, 旧压缩缓存不足以证明中间的恢复过程
            group, decreased = checker(group)
            first, last = group[0], group[-1]
            points = {}
            segment = 0
            previous = 0
            for _, _, at, used in group:
                if preserve_resets and used == 0 and previous > 0:
                    segment += 1
                previous = used
                key = (segment, int(at // 86400), used)
                values = points.setdefault(key, [])
                if not values:
                    values.append({"at": at, "used": used})
                elif len(values) == 1:
                    values.append({"at": at, "used": used})
                else:
                    values[-1] = {"at": at, "used": used}
            windows.append({"resetsAt": first[1], "firstAt": first[2], "firstUsed": first[3],
                            "lastAt": last[2], "lastUsed": last[3], "maxUsed": max(r[3] for r in group),
                            "decreased": decreased,
                            "observations": sorted([p for pair in points.values() for p in pair], key=lambda p: p["at"])})
        return windows

    def export(self, rows=None):
        if rows is None:
            rows = self.connection.execute("SELECT session,reset,at,used FROM samples ORDER BY reset,at,used").fetchall()
        windows = self.build_windows(rows)
        return {"schema": 1, "complete": self.complete, "generatedAt": time.time(),
                "accountKey": codex_account_key(self.home), "windows": windows}


class SourceQuotaHistory(ValuationLedger):
    """跨设备额度证据使用独立缓存, 旧 valuation 命令与数据库保持原样"""

    def __init__(self, directory, home, budget, read_only=False):
        super().__init__(directory, home, budget, "quota-history-v1.sqlite", read_only)
        if not read_only:
            self.connection.executescript("""
                CREATE TABLE IF NOT EXISTS sample_scope(id TEXT PRIMARY KEY,account TEXT,plan TEXT);
                CREATE TABLE IF NOT EXISTS history_state(key TEXT PRIMARY KEY,value TEXT);
            """)
        metadata = dict(self.connection.execute("SELECT key,value FROM history_state"))
        self.complete = metadata.get("complete") == "true" and metadata.get("turnAuthScanned") == "true"
        self.scanned_at = float(metadata.get("scannedAt", 0))

    def record_sample(self, identity, state, reset, at, used, limits):
        super().record_sample(identity, state, reset, at, used, limits)
        account = limits.get("account_id")
        account = digest("codex-account", account) if isinstance(account, str) and account else state.get("account")
        plan = limits.get("plan_type")
        plan = plan.lower() if isinstance(plan, str) and len(plan) <= 64 else None
        self.connection.execute("INSERT OR REPLACE INTO sample_scope VALUES(?,?,?)", (identity, account, plan))

    def scan(self):
        self.complete = True
        super().scan()
        self.scanned_at = time.time()
        self.connection.execute("DELETE FROM sample_scope WHERE id NOT IN (SELECT id FROM samples)")
        self.connection.executemany("INSERT OR REPLACE INTO history_state VALUES(?,?)",
                                    [("complete", encode(self.complete)), ("turnAuthScanned", "true"), ("scannedAt", str(self.scanned_at))])
        self.connection.commit()

    def export(self, account_key=None):
        rows = self.connection.execute("""SELECT s.session,s.reset,s.at,s.used,p.plan FROM samples s
            LEFT JOIN sample_scope p ON p.id=s.id WHERE p.account IS NULL OR p.account=? ORDER BY s.reset,s.at,s.used""", (account_key,)).fetchall()
        result = super().export([row[:4] for row in rows])
        plans = []
        for _, reset, at, _, plan in sorted(rows, key=lambda r: r[2]):
            if plan and (not plans or plans[-1]["plan"] != plan or abs(plans[-1]["resetsAt"] - reset) > 2):
                plans.append({"at": at, "resetsAt": reset, "plan": plan})
        result.update(ready=True, scannedAt=self.scanned_at, plans=plans[-1000:])
        return result


def codex_account_key(home):
    path = home / "auth.json"
    if path.is_symlink() or codex_authentication_type(home) != "oauth":
        return None
    try:
        with path.open("rb") as stream:
            value = json.loads(stream.read(65536))
        account = (value.get("tokens") or {}).get("account_id")
        return digest("codex-account", account) if isinstance(account, str) and account else None
    except (OSError, ValueError, AttributeError):
        return None


class TokenValueHistory(ValuationLedger):
    """独立的逐请求计价证据, 不改写设备统计与额度历史"""

    filename = "token-value-v1.sqlite"
    max_records = 60000
    context_version = 2

    def __init__(self, directory, home, budget, read_only=False):
        super().__init__(directory, home, budget, self.filename, read_only)
        self.cutoff = time.time() - 70 * 86400
        if not read_only:
            self.connection.executescript("""
                CREATE TABLE IF NOT EXISTS usage (
                    id TEXT PRIMARY KEY,at REAL,model TEXT,speed TEXT,input INTEGER,cached INTEGER,output INTEGER,
                    auth TEXT,account TEXT);
                CREATE INDEX IF NOT EXISTS usage_at ON usage(at);
                CREATE TABLE IF NOT EXISTS token_state(key TEXT PRIMARY KEY,value TEXT);
                CREATE TABLE IF NOT EXISTS request_inputs(id TEXT PRIMARY KEY, input_tokens INTEGER NOT NULL) WITHOUT ROWID;
                CREATE TABLE IF NOT EXISTS thread_links(session TEXT PRIMARY KEY, parent TEXT NOT NULL) WITHOUT ROWID;
                CREATE TABLE IF NOT EXISTS thread_speeds(session TEXT NOT NULL, at REAL NOT NULL, speed TEXT NOT NULL, PRIMARY KEY(session, at)) WITHOUT ROWID;
                CREATE TABLE IF NOT EXISTS usage_turns(id TEXT PRIMARY KEY, session TEXT NOT NULL, turn_at REAL NOT NULL, local_speed_at REAL) WITHOUT ROWID;
                CREATE INDEX IF NOT EXISTS usage_turns_session ON usage_turns(session);
            """)
        metadata = dict(self.connection.execute("SELECT key,value FROM token_state"))
        self.context_scanned = "contextScannedAt" in metadata
        saved_version = int(metadata.get("contextVersion", "1" if self.context_scanned else "0"))
        self.exported_context_version = saved_version if saved_version > 0 else None
        self.complete = metadata.get("contextComplete", metadata.get("complete")) == "true" and metadata.get("turnAuthScanned") == "true"
        self.scanned_at = float(metadata.get("contextScannedAt", metadata.get("scannedAt", 0)))
        self.has_request_inputs = not read_only or self.connection.execute(
            "SELECT 1 FROM sqlite_master WHERE type='table' AND name='request_inputs'").fetchone() is not None
        self.has_turn_tables = not read_only

    @staticmethod
    def file_key(path):
        # 旧采集器也可能续写账本, 独立游标从原始请求补证且不会覆盖旧游标
        return digest("token-value-turn-auth-v1", str(path))

    def scan_file(self, path):
        try:
            if path.stat().st_mtime < self.cutoff:
                return
        except OSError:
            self.complete = False
            return
        super().scan_file(path)

    @staticmethod
    def authentication(state):
        if state.get("auth") in ("oauth", "api"):
            return state["auth"]
        if state.get("confirmedOauth") and state.get("provider", "unknown") in ("openai", "unknown"):
            return "oauth"
        return "unknown" if state.get("provider", "unknown") in ("openai", "unknown") else "api"

    @staticmethod
    def normalize_service_tier(speed):
        if speed is None or isinstance(speed, str):
            return {None: "standard", "default": "standard", "priority": "fast"}.get(speed, text(speed, 40))
        return "unsupported"

    def observe(self, row, state):
        payload = row.get("payload")
        date = timestamp(row.get("timestamp"))
        if not isinstance(payload, dict) or not date or date.timestamp() > time.time() + 60:
            return
        typ = row.get("type")
        sub = payload.get("type")
        at = date.timestamp()
        if typ == "session_meta":
            session = digest("codex-session", payload.get("id", payload.get("session_id", state["session"])))
            if state["session"] != session:
                state.clear()
                state["session"] = session
            source = payload.get("source")
            subagent = source.get("subagent") if isinstance(source, dict) else None
            spawn = subagent.get("thread_spawn") if isinstance(subagent, dict) else None
            parent_id = spawn.get("parent_thread_id") if isinstance(spawn, dict) else None
            if self.has_turn_tables and isinstance(parent_id, str) and parent_id:
                parent_session = digest("codex-session", parent_id)
                self.connection.execute("INSERT OR REPLACE INTO thread_links VALUES(?,?)", (state["session"], parent_session))
        if typ == "turn_context" and isinstance(payload.get("turn_id"), str) and payload["turn_id"]:
            turn = digest("codex-value-turn", payload["turn_id"])
            if state.get("turn") != turn:
                state["turnHadUsage"] = False
            state["turn"] = turn
            state["turnStarts"] = (state.get("turnStarts", []) + [[state["session"], turn, at]])[-128:]
            model = text(payload.get("model"), 120)
            if model and model not in ("unknown", "未知"):
                # 回执可能在下一轮开始后才落盘, 保留同一会话近期已生效的轮次模型
                evidence = [state["session"], turn, at, model]
                state["turnModels"] = (state.get("turnModels", []) + [evidence])[-128:]
            bound_speed = self.normalize_service_tier(payload["service_tier"]) if "service_tier" in payload else state.get("speed")
            bound_speed_at = at if "service_tier" in payload else state.get("speedAt")
            if bound_speed is not None:
                # 轮次开始时已生效的速度不会因轮次中途切换配置而改变当前轮计费
                speed_evidence = [state["session"], turn, at, bound_speed, bound_speed_at]
                state["turnSpeeds"] = (state.get("turnSpeeds", []) + [speed_evidence])[-128:]
        settings = payload.get("thread_settings", {}) if typ == "event_msg" and sub == "thread_settings_applied" else payload
        if isinstance(settings, dict) and (typ in ("session_meta", "turn_context") or sub == "thread_settings_applied"):
            provider = codex_provider_origin(settings)
            if provider and provider != state.get("provider"):
                state["provider"] = provider
                for key in ("auth", "account", "confirmedOauth", "confirmedAccount", "pending", "speed", "speedAt", "turnSpeeds"):
                    state.pop(key, None)
            if "auth_mode" in settings:
                auth = codex_login_mode(settings["auth_mode"])
                if state.get("auth") != auth:
                    state.pop("pending", None)
                    state.pop("confirmedOauth", None)
                    state.pop("confirmedAccount", None)
                state["auth"] = auth
            if isinstance(settings.get("account_id"), str):
                state["account"] = digest("codex-account", settings["account_id"])
            if isinstance(settings.get("model"), str):
                state["model"] = text(settings["model"], 120)
            if "service_tier" in settings:
                speed = self.normalize_service_tier(settings["service_tier"])
                state["speed"] = speed
                state["speedAt"] = at
                if self.has_turn_tables and at >= self.cutoff:
                    self.connection.execute("INSERT OR REPLACE INTO thread_speeds VALUES(?,?,?)", (state["session"], at, speed))
                # 首轮 turn_context 可能紧接在 thread_settings_applied 前落盘, 尚无请求时补绑轮次速度
                current_turn = state.get("turn")
                if current_turn and not state.get("turnHadUsage"):
                    existing = next((entry[3] for entry in reversed(state.get("turnSpeeds", []))
                                     if entry[1] == current_turn and entry[0] == state["session"]), None)
                    if existing is None:
                        state["turnSpeeds"] = (state.get("turnSpeeds", []) + [[state["session"], current_turn, at, speed, at]])[-128:]
        if typ not in ("session_meta", "turn_context", "token_usage_record") and sub not in ("thread_settings_applied", "token_count"):
            return
        login_turn, login_scope, is_current_turn, selected = self.subscription_record_context(state, payload, typ, sub)
        if typ == "token_usage_record" and isinstance(payload.get("usage"), dict) and payload.get("response_id"):
            state["exactUsage"] = True
            identity = digest("codex-value-response", payload["response_id"])
            turn_id = payload.get("turn_id")
            turn_model = None
            turn_speed = None
            turn_speed_at = state.get("speedAt")
            turn_at = at
            if isinstance(turn_id, str) and turn_id:
                turn = digest("codex-value-turn", turn_id)
                if turn == state.get("turn"):
                    state["turnHadUsage"] = True
                turn_model = next((model for session, key, observed, model in reversed(state.get("turnModels", []))
                                   if key == turn and session == state["session"] and observed <= at), None)
                speed_match = next((entry for entry in reversed(state.get("turnSpeeds", []))
                                    if entry[1] == turn and entry[0] == state["session"] and entry[2] <= at), None)
                if speed_match is not None:
                    turn_speed = speed_match[3]
                    turn_speed_at = speed_match[4] if len(speed_match) > 4 else speed_match[2]
                turn_at = next((observed for session, key, observed in reversed(state.get("turnStarts", []))
                                if key == turn and session == state["session"] and observed <= at), at)
            if self.record_usage(identity, payload["usage"], selected, at, turn_model, turn_speed, turn_at, turn_speed_at):
                supplied = payload["usage"].get("input_tokens")
                if type(supplied) is int:
                    self.connection.execute("INSERT OR IGNORE INTO request_inputs VALUES(?,?)", (identity, supplied))
                if self.authentication(selected) == "unknown":
                    state["pending"] = [identity]
                    state["pendingTurn"] = login_turn
                else:
                    state.pop("pending", None)
        elif typ == "event_msg" and sub == "token_count":
            limits = payload.get("rate_limits")
            receipt = (has_codex_plan(limits) and self.authentication(selected) != "api"
                       and (selected.get("provider") == "openai" or selected.get("auth") == "oauth"))
            account = limits.get("account_id") if isinstance(limits, dict) else None
            account = digest("codex-account", account) if isinstance(account, str) and account else selected.get("account") or selected.get("confirmedAccount")
            if receipt:
                pending = state.pop("pending", []) if state.get("pendingTurn", "") == login_turn else []
                login_scope["auth"] = "oauth"
                if account:
                    login_scope["account"] = account
                if is_current_turn and self.authentication(state) != "api":
                    state["confirmedOauth"] = True
                    if account:
                        state["confirmedAccount"] = account
                for identity in pending:
                    self.connection.execute("UPDATE usage SET auth='oauth',account=COALESCE(?,account) WHERE id=? AND auth='unknown'", (account, identity))
            elif not state.get("confirmedOauth") and state.get("pendingTurn", "") == login_turn:
                # 尚未确认订阅身份的会话收到空回执时丢弃待配对记录, 避免后续无关回执误补
                state.pop("pending", None)
            info = payload.get("info")
            total = info.get("total_token_usage") if isinstance(info, dict) else None
            if isinstance(total, dict):
                previous = state.get("total", {})
                if not state.get("exactUsage"):
                    fields = ("input_tokens", "cached_input_tokens", "output_tokens")
                    delta = {key: max(0, number(total.get(key)) - previous.get(key, 0)) for key in fields}
                    context = dict(selected, account=account)
                    if receipt:
                        context["auth"] = "oauth"
                    self.record_usage(digest("codex-value-cumulative", state["session"], total), delta, context, at)
                state["total"] = {key: max(number(value), previous.get(key, 0)) for key, value in total.items()}

    def record_usage(self, identity, usage, state, at, turn_model=None, turn_speed=None, turn_at=None, local_speed_at=None):
        values = [usage.get(key, 0) for key in ("input_tokens", "cached_input_tokens", "output_tokens")]
        if at < self.cutoff or not all(type(value) is int and 0 <= value <= 10**15 for value in values):
            return False
        supplied, cached, output = values
        if cached > supplied or supplied + output == 0:
            return False
        resolved_speed = turn_speed if turn_speed is not None else state.get("speed")
        account = state.get("account") or state.get("confirmedAccount")
        self.connection.execute("""INSERT INTO usage VALUES(?,?,?,?,?,?,?,?,?) ON CONFLICT(id) DO UPDATE SET
            model=CASE WHEN usage.model='unknown' OR (usage.model=? AND usage.input=excluded.input
                       AND usage.cached=excluded.cached AND usage.output=excluded.output) THEN excluded.model ELSE usage.model END,
            speed=CASE WHEN usage.speed IS NULL OR (excluded.speed IS NOT NULL AND usage.input=excluded.input
                       AND usage.cached=excluded.cached AND usage.output=excluded.output) THEN excluded.speed ELSE usage.speed END,
            auth=CASE WHEN usage.auth='api' THEN 'api' WHEN excluded.auth!='unknown' THEN excluded.auth ELSE usage.auth END,
            account=COALESCE(excluded.account,usage.account)
            """, (identity, at, turn_model or state.get("model", "unknown"), resolved_speed, supplied - cached, cached, output,
                  self.authentication(state), account, state.get("model") if turn_model else None))
        if self.has_turn_tables:
            self.connection.execute(
                "INSERT OR REPLACE INTO usage_turns VALUES(?,?,?,?)",
                (identity, state["session"], turn_at if turn_at is not None else at, local_speed_at)
            )
        return True

    def propagate_parent_speeds(self):
        if not self.has_turn_tables:
            return
        links = dict(self.connection.execute("SELECT session,parent FROM thread_links"))
        if not links:
            return
        speeds_by_session = {}
        for session, at, speed in self.connection.execute("SELECT session,at,speed FROM thread_speeds ORDER BY session,at"):
            speeds_by_session.setdefault(session, []).append((at, speed))
        if not speeds_by_session:
            return
        updates = []
        for session in links:
            ancestors = []
            current = links.get(session)
            seen = {session}
            while current and current not in seen and len(ancestors) < 8:
                seen.add(current)
                ancestors.append(current)
                current = links.get(current)
            ancestor_events = sorted(
                event for ancestor in ancestors for event in speeds_by_session.get(ancestor, ())
            )
            if not ancestor_events:
                continue
            rows = self.connection.execute(
                "SELECT id,turn_at,local_speed_at FROM usage_turns WHERE session=?", (session,)
            ).fetchall()
            for identity, turn_at, local_speed_at in rows:
                floor_at = local_speed_at if local_speed_at is not None else -1.0
                chosen = None
                for event_at, speed in ancestor_events:
                    if event_at > turn_at:
                        break
                    if event_at > floor_at:
                        chosen = speed
                if chosen is not None:
                    updates.append((chosen, identity, chosen))
        if updates:
            self.connection.executemany(
                "UPDATE usage SET speed=? WHERE id=? AND (speed IS NULL OR speed!=?)", updates
            )

    def scan(self):
        self.complete = True
        super().scan()
        self.propagate_parent_speeds()
        self.scanned_at = time.time()
        self.connection.execute("DELETE FROM usage WHERE at<?", (self.cutoff,))
        self.connection.execute("DELETE FROM request_inputs WHERE id NOT IN (SELECT id FROM usage)")
        self.connection.execute("DELETE FROM usage_turns WHERE id NOT IN (SELECT id FROM usage)")
        self.connection.execute("DELETE FROM thread_speeds WHERE at<?", (self.cutoff,))
        self.connection.executemany("INSERT OR REPLACE INTO token_state VALUES(?,?)",
                                    [("complete", encode(self.complete)), ("scannedAt", str(self.scanned_at)),
                                     ("contextComplete", encode(self.complete)), ("contextScannedAt", str(self.scanned_at)),
                                     ("contextVersion", str(self.context_version)), ("turnAuthScanned", "true")])
        self.connection.commit()
        self.context_scanned = True
        self.exported_context_version = self.context_version

    def export(self, account_key):
        request_input = "(SELECT input_tokens FROM request_inputs WHERE id=usage.id)" if self.has_request_inputs else "NULL"
        rows = self.connection.execute(f"""SELECT id,at,model,speed,input,cached,output,{request_input} FROM usage
            WHERE auth='oauth' AND (account IS NULL OR account=?) AND at>=? ORDER BY at DESC,id LIMIT ?""",
            (account_key, self.cutoff, self.max_records + 1)).fetchall()
        unknown_days = dict(self.connection.execute("""SELECT CAST(CAST(at/86400 AS INTEGER) AS TEXT),COUNT(*) FROM usage
            WHERE auth='unknown' AND at>=? AND (account IS NULL OR account=?) GROUP BY CAST(at/86400 AS INTEGER)""",
            (self.cutoff, account_key)))
        return {"schema": 1, "ready": True, "complete": self.complete, "generatedAt": time.time(),
                "scannedAt": self.scanned_at, "accountKey": codex_account_key(self.home),
                "requestContextVersion": self.exported_context_version,
                "truncated": len(rows) > self.max_records, "unattributedCount": sum(unknown_days.values()), "unattributedDays": unknown_days,
                "records": [{"id": row[0], "at": row[1], "model": row[2], "speed": row[3],
                             "tokens": dict(zip(("input", "cached", "output"), row[4:7])),
                             **({"requestInputTokens": row[7]} if row[7] == row[4] + row[5] else {})}
                            for row in rows[:self.max_records]]}


BRIDGE_EVENTS = ("UserPromptSubmit", "PreToolUse", "PostToolUse", "PermissionRequest", "Stop", "SessionEnd")


class BridgeConfigurationError(ValueError):
    pass


def bridge_script_source():
    source = globals().get("CODEXBAR_SCRIPT_SOURCE")
    return source if source is not None else pathlib.Path(__file__).read_bytes()


def atomic_write(path, data):
    descriptor, temporary = tempfile.mkstemp(prefix=".codexbar-", dir=str(path.parent))
    try:
        with os.fdopen(descriptor, "wb") as stream:
            stream.write(data)
            stream.flush()
            os.fsync(stream.fileno())
        os.replace(temporary, path)
    finally:
        if os.path.exists(temporary):
            os.unlink(temporary)


def configure_claude(claude_home, uninstall=False, include_hooks=True):
    claude_home = claude_home.expanduser()
    settings_path = claude_home / "settings.json"
    if settings_path.is_symlink():
        raise BridgeConfigurationError("Claude 设置是符号链接, 请手动接入")
    bridge = claude_home / "codexbar-usage"
    bridge.mkdir(parents=True, exist_ok=True, mode=0o700)
    (bridge / "signals").mkdir(exist_ok=True, mode=0o700)
    journal_path = bridge / "installation.json"
    lock = open(bridge / "installation.lock", "a")
    try:
        lock_file(lock)
        original = settings_path.read_bytes() if settings_path.exists() else b"{}"
        settings = json.loads(original)
        if not isinstance(settings, dict):
            raise BridgeConfigurationError("Claude 设置格式无效")
        journal = json.loads(journal_path.read_text()) if journal_path.exists() else None
        if uninstall:
            if not journal:
                return
            current_sl = settings.get("statusLine")
            expected_cmd = (journal.get("installedStatusLine") or {}).get("command")
            if current_sl != journal["installedStatusLine"] and (not isinstance(current_sl, dict) or current_sl.get("command") != expected_cmd):
                raise BridgeConfigurationError("状态栏已被其他程序修改, 请手动检查, 已保留现有配置")
            if journal["originalStatusLine"] is None:
                settings.pop("statusLine", None)
            else:
                settings["statusLine"] = journal["originalStatusLine"]
            hooks = settings.get("hooks", {})
            if journal.get("hookGroup") and isinstance(hooks, dict):
                for event in BRIDGE_EVENTS:
                    if isinstance(hooks.get(event), list):
                        hooks[event] = [group for group in hooks[event] if group != journal["hookGroup"]]
                        if not hooks[event]:
                            hooks.pop(event)
                if not hooks and not journal.get("hadHooks", True):
                    settings.pop("hooks", None)
        else:
            if journal:
                current_sl = settings.get("statusLine")
                expected_cmd = (journal.get("installedStatusLine") or {}).get("command")
                orig_sl = journal.get("originalStatusLine")
                if current_sl not in (journal["installedStatusLine"], orig_sl) and (
                    not isinstance(current_sl, dict) or current_sl.get("command") != expected_cmd
                ):
                    raise BridgeConfigurationError("状态栏配置已经变化, 请先检查现有接入")
            previous = journal["originalStatusLine"] if journal else settings.get("statusLine")
            if previous is not None and (not isinstance(previous, dict) or previous.get("type") not in (None, "command") or not isinstance(previous.get("command"), str)):
                raise BridgeConfigurationError("当前状态栏不是 command 类型, 请手动接入")
            script_path = bridge / "collector.py"
            atomic_write(script_path, bridge_script_source())
            command = shlex.join([sys.executable, str(script_path), "claude-statusline", "--claude-home", str(claude_home)])
            installed = dict(previous or {})
            installed.update(type="command", command=command)
            # 升级包装器沿用安装期间的重绘间隔, 卸载仍恢复原命令的配置
            if journal and current_sl == journal["installedStatusLine"] and "refreshInterval" in current_sl:
                installed["refreshInterval"] = current_sl["refreshInterval"]
            had_hooks = journal.get("hadHooks", True) if journal else "hooks" in settings
            group = None
            if include_hooks:
                hook_command = shlex.join([sys.executable, str(script_path), "claude-hook", "--claude-home", str(claude_home)])
                group = {"hooks": [{"type": "command", "command": hook_command, "timeout": 2}]}
                hooks = settings.setdefault("hooks", {})
                if not isinstance(hooks, dict) or any(not isinstance(hooks.get(event, []), list) for event in BRIDGE_EVENTS):
                    raise BridgeConfigurationError("Claude Hook 设置格式无效")
                for event in BRIDGE_EVENTS:
                    if journal and journal.get("hookGroup") and event in hooks:
                        hooks[event] = [g for g in hooks[event] if g != journal["hookGroup"]]
                    hooks.setdefault(event, []).append(group)
            elif journal and journal.get("hookGroup") and isinstance(settings.get("hooks"), dict):
                hooks = settings["hooks"]
                for event in BRIDGE_EVENTS:
                    if isinstance(hooks.get(event), list):
                        hooks[event] = [g for g in hooks[event] if g != journal["hookGroup"]]
                        if not hooks[event]:
                            hooks.pop(event)
                if not hooks and not had_hooks:
                    settings.pop("hooks", None)
            settings["statusLine"] = installed
            journal = {"originalStatusLine": previous, "installedStatusLine": installed, "hookGroup": group, "hadHooks": had_hooks}
            atomic_write(journal_path, encode(journal).encode())
        current = settings_path.read_bytes() if settings_path.exists() else b"{}"
        if current != original:
            raise BridgeConfigurationError("Claude 设置同时发生变化, 请重试")
        atomic_write(settings_path, (json.dumps(settings, ensure_ascii=False, indent=2) + "\n").encode())
        if uninstall:
            journal_path.unlink()
    finally:
        lock.close()


def configure_gemini(gemini_home, uninstall=False):
    gemini_home = gemini_home.expanduser()
    settings_path = gemini_home / "settings.json"
    if settings_path.is_symlink():
        raise BridgeConfigurationError("Gemini (agy) 设置是符号链接, 请手动接入")
    bridge = gemini_home / "codexbar-usage"
    bridge.mkdir(parents=True, exist_ok=True, mode=0o700)
    (bridge / "signals").mkdir(exist_ok=True, mode=0o700)
    journal_path = bridge / "installation.json"
    lock = open(bridge / "installation.lock", "a")
    try:
        lock_file(lock)
        original = settings_path.read_bytes() if settings_path.exists() else b"{}"
        settings = json.loads(original) if original.strip() else {}
        if not isinstance(settings, dict):
            raise BridgeConfigurationError("Gemini (agy) 设置格式无效")
        journal = json.loads(journal_path.read_text()) if journal_path.exists() else None
        if uninstall:
            if not journal:
                return
            current_sl = settings.get("statusLine")
            expected_cmd = journal.get("installedCommand")
            if isinstance(current_sl, dict) and current_sl.get("command") != expected_cmd:
                raise BridgeConfigurationError("Gemini 状态栏已被其他程序修改, 已保留现有配置")
            if journal.get("originalStatusLine") is None:
                settings.pop("statusLine", None)
            else:
                settings["statusLine"] = journal["originalStatusLine"]
        else:
            current_sl = settings.get("statusLine")
            if journal:
                expected_cmd = journal.get("installedCommand")
                orig_sl = journal.get("originalStatusLine")
                orig_cmd = orig_sl.get("command") if isinstance(orig_sl, dict) else None
                cur_cmd = current_sl.get("command") if isinstance(current_sl, dict) else None
                if current_sl is not None and cur_cmd not in (expected_cmd, orig_cmd):
                    raise BridgeConfigurationError("Gemini 状态栏配置已经变化, 请先检查现有接入")
                previous = orig_sl
            else:
                previous = current_sl
            if previous is not None:
                if isinstance(previous, bool):
                    previous = None
                elif not isinstance(previous, dict) or previous.get("type") not in (None, "command") or not isinstance(previous.get("command"), str):
                    raise BridgeConfigurationError("当前 Gemini 状态栏不是 command 类型, 请手动接入")
            script_path = bridge / "collector.py"
            atomic_write(script_path, bridge_script_source())
            command = shlex.join([sys.executable, str(script_path), "gemini-statusline", "--gemini-home", str(gemini_home)])
            if previous is None:
                # 保留 agy 官方默认内置状态栏, 探针脚本静默采集不额外输出空行
                installed = {"type": "command", "command": command, "stack_with_default": True}
            else:
                installed = dict(previous)
                installed.update(type="command", command=command)
            settings["statusLine"] = installed
            journal = {"originalStatusLine": previous, "installedCommand": command, "installedStatusLine": installed}
            atomic_write(journal_path, encode(journal).encode())
        current = settings_path.read_bytes() if settings_path.exists() else b"{}"
        if current != original:
            raise BridgeConfigurationError("Gemini 设置同时发生变化, 请重试")
        settings_path.parent.mkdir(parents=True, exist_ok=True, mode=0o700)
        atomic_write(settings_path, (json.dumps(settings, ensure_ascii=False, indent=2) + "\n").encode())
        os.chmod(settings_path, 0o600)
        if uninstall:
            journal_path.unlink(missing_ok=True)
    finally:
        lock.close()


def format_quota_windows(provider, rate_limits, observed_at):
    windows = []
    for key, label in (("five_hour", "5h"), ("seven_day", "7d")):
        win = rate_limits.get(key) if isinstance(rate_limits, dict) else None
        if not isinstance(win, dict):
            continue
        used = win.get("used_percentage")
        if isinstance(used, bool) or not isinstance(used, (int, float)) or not math.isfinite(used) or not 0 <= used <= 100:
            continue
        rst = number(win.get("resets_at")) or None
        windows.append({"name": label, "usedPercent": float(used), "resetsAt": rst})
    if not windows:
        return None
    return {"provider": provider, "observedAt": observed_at, "windows": windows}


def update_live_state_file(bridge_dir, session_hash, entry, latest_quota=None, active_account=None, raw_cid="", accepted_quota_out=None,
                           persist_quota=None):
    live_path = bridge_dir / "live-state.json"
    lock_path = bridge_dir / "live-state.lock"
    with open(lock_path, "a") as lock:
        lock_file(lock)
        try:
            data = json.loads(live_path.read_text()) if live_path.is_file() else {}
        except (OSError, ValueError):
            data = {}
        tasks = data.get("tasks") if isinstance(data, dict) and isinstance(data.get("tasks"), dict) else {}
        existing_quota = data.get("latestQuota") if isinstance(data, dict) and isinstance(data.get("latestQuota"), dict) else None
        prev_account = data.get("activeAccount") if isinstance(data, dict) and isinstance(data.get("activeAccount"), str) else None
        owners = data.get("owners") if isinstance(data, dict) and isinstance(data.get("owners"), dict) else {}
        if raw_cid and active_account:
            owners[raw_cid] = active_account
            if len(owners) > 2000:
                owners = dict(list(owners.items())[-2000:])
        account_switched = bool(active_account and prev_account and active_account != prev_account)
        if account_switched:
            existing_quota = None
        now_ts = time.time()
        chosen_quota = existing_quota
        quota_accepted = bool(latest_quota)
        if latest_quota:
            if latest_quota.get("provider") == "claude":
                prev = tasks.get(session_hash)
                if not prev or prev.get("quotaFingerprint") != entry.get("quotaFingerprint") or not existing_quota:
                    chosen_quota = merge_claude_quota(latest_quota, existing_quota, now_ts)
                elif prev.get("tokenUsage") == entry.get("tokenUsage"):
                    quota_accepted = False
            elif not existing_quota or prefer_quota(latest_quota, existing_quota, now_ts):
                chosen_quota = latest_quota
            elif gemini_quota_priority(existing_quota, now_ts)[0] and not gemini_quota_priority(latest_quota, now_ts)[0]:
                # 同一账号已有未过期 5h 完整快照时, 缺失 5h 的临时兜底快照不覆盖指纹或写入信号
                quota_accepted = False
        if accepted_quota_out is not None:
            accepted_quota_out.append(quota_accepted)
        if persist_quota is not None:
            # 与状态栏共用锁, 慢查询不能把较新账号或额度覆盖回去
            if not quota_accepted or (existing_quota and existing_quota.get("observedAt", 0) > latest_quota["observedAt"]) or (
                    account_switched and data.get("updatedAt", 0) > latest_quota["observedAt"]):
                return False
            # 主动查询已核实本次账号和采样时间, 套餐恢复后周截止可以早于缓存
            persist_quota()
            chosen_quota = latest_quota
        if session_hash and entry:
            tasks = {k: v for k, v in tasks.items() if isinstance(v, dict) and now_ts - float(v.get("updatedAt", 0)) < 86400}
            prev = tasks.get(session_hash)
            if not quota_accepted:
                entry["quotaFingerprint"] = prev.get("quotaFingerprint", "") if prev else ""
            if prev:
                entry["startedAt"] = prev.get("startedAt", entry["updatedAt"])
                if prev.get("state") == entry["state"]:
                    entry["stateChangedAt"] = prev.get("stateChangedAt", entry["updatedAt"])
                else:
                    entry["stateChangedAt"] = entry["updatedAt"]
            else:
                entry["startedAt"] = entry["updatedAt"]
                entry["stateChangedAt"] = entry["updatedAt"]
            should_append_signal = (
                prev is None
                or account_switched
                or prev.get("state") != entry["state"]
                or prev.get("quotaFingerprint") != entry.get("quotaFingerprint")
                or now_ts - float(prev.get("lastSignalAt", 0)) >= 60
            )
            if should_append_signal:
                entry["lastSignalAt"] = now_ts
            elif prev:
                entry["lastSignalAt"] = prev.get("lastSignalAt", 0)
            tasks[session_hash] = entry
        else:
            should_append_signal = quota_accepted or account_switched
        out_payload = {"updatedAt": now_ts, "tasks": tasks}
        effective_account = active_account or prev_account
        if effective_account:
            out_payload["activeAccount"] = effective_account
        if owners:
            out_payload["owners"] = owners
        if chosen_quota:
            out_payload["latestQuota"] = keep_expired_gemini_window(chosen_quota, existing_quota, now_ts)
        atomic_write(live_path, encode(out_payload).encode())
        return should_append_signal


def capture_claude(raw, claude_home, statusline=False):
    payload = json.loads(raw)
    if not isinstance(payload, dict) or not isinstance(payload.get("session_id"), str):
        return
    event = "statusline" if statusline else payload.get("hook_event_name")
    if event not in BRIDGE_EVENTS and event != "statusline":
        return
    now = dt.datetime.now(dt.timezone.utc)
    now_ts = now.timestamp()
    model = payload.get("model")
    if isinstance(model, dict):
        model = model.get("id")
    session_hash = digest("claude-session", payload["session_id"])
    project_name = text(pathlib.PurePath(payload.get("cwd") or "未知").name)
    model_name = text(model)
    record = {"type": "codexbar_signal", "timestamp": now.isoformat(), "event": event,
              "id": str(uuid.uuid4()), "session": session_hash,
              "project": project_name, "model": model_name}
    limits = payload.get("rate_limits")
    rate_limits = {}
    if statusline and isinstance(limits, dict):
        for name in ("five_hour", "seven_day"):
            window = limits.get(name)
            if isinstance(window, dict):
                used = window.get("used_percentage")
                if isinstance(used, (int, float)) and not isinstance(used, bool) and math.isfinite(used) and 0 <= used <= 100:
                    rate_limits[name] = {"used_percentage": used, "resets_at": number(window.get("resets_at")) or None}
        if rate_limits:
            record["rateLimits"] = rate_limits
    bridge_dir = claude_home.expanduser() / "codexbar-usage"
    bridge_dir.mkdir(parents=True, exist_ok=True, mode=0o700)
    if statusline:
        ctx = payload.get("context_window") or {}
        cur = ctx.get("current_usage") if isinstance(ctx, dict) else None
        token_usage = None
        if isinstance(cur, dict):
            in_t = number(cur.get("input_tokens"))
            cr_t = number(cur.get("cache_read_input_tokens"))
            cw_t = number(cur.get("cache_creation_input_tokens"))
            out_t = number(ctx.get("total_output_tokens") or cur.get("output_tokens"))
            if in_t + cr_t + cw_t + out_t > 0:
                total_in = in_t + cr_t + cw_t
                token_usage = {
                    "input_tokens": total_in,
                    "cached_input_tokens": cr_t,
                    "cache_write_input_tokens": cw_t,
                    "output_tokens": out_t,
                    "total_tokens": total_in + out_t
                }
        entry = {
            "id": session_hash, "provider": "claude", "state": "running",
            "project": project_name or "未知", "modelName": model_name or None,
            "updatedAt": now_ts, "tokenUsage": token_usage,
            "quotaFingerprint": encode(rate_limits) if rate_limits else ""
        }
        effort = payload.get("effort")
        level = effort.get("level") if isinstance(effort, dict) else None
        if level in ("low", "medium", "high", "xhigh", "max"):
            entry["effort"] = level
        # 会话开关只用于实时展示, 不能据此认定某次请求按加速价计费
        if isinstance(payload.get("fast_mode"), bool):
            entry["fastMode"] = payload["fast_mode"]
        try:
            accepted = []
            update_live_state_file(bridge_dir, session_hash, entry, latest_quota=format_quota_windows("claude", rate_limits, now_ts),
                                   accepted_quota_out=accepted)
            # 定时重绘不构成独立回执, 尤其不能把短暂的零值续成已确认的重置
            if not any(accepted):
                record.pop("rateLimits", None)
        except (OSError, BlockingIOError):
            pass
    directory = bridge_dir / "signals"
    directory.mkdir(parents=True, exist_ok=True, mode=0o700)
    path = directory / (now.strftime("%Y-%m-%d") + ".jsonl")
    descriptor = os.open(path, os.O_WRONLY | os.O_APPEND | os.O_CREAT | os.O_NOFOLLOW, 0o600)
    try:
        lock_file(descriptor)
        os.write(descriptor, (encode(record) + "\n").encode())
    finally:
        os.close(descriptor)


def capture_gemini(raw, gemini_home):
    payload = json.loads(raw)
    if not isinstance(payload, dict):
        return
    cid = payload.get("conversation_id") or payload.get("session_id") or ""
    if not isinstance(cid, str):
        cid = ""
    now = dt.datetime.now(dt.timezone.utc)
    now_ts = now.timestamp()
    session_hash = digest("gemini-session", cid) if cid else digest("gemini-session", "idle")
    ws = payload.get("workspace") if isinstance(payload.get("workspace"), dict) else {}
    cwd = ws.get("current_dir") or ws.get("project_dir") or payload.get("cwd") or ""
    project_name = text(pathlib.PurePath(cwd.rstrip("/") or "未知").name) if isinstance(cwd, str) and cwd else "未知"
    model_val = payload.get("model")
    model_obj = model_val if isinstance(model_val, dict) else {}
    raw_model = text(model_obj.get("id") or model_obj.get("display_name") or (model_val if isinstance(model_val, str) else ""))
    effort = text((model_obj.get("effort") or model_obj.get("effort_level") or "").strip().lower(), 40)
    if not effort and raw_model:
        matched = re.search(r"\((Low|Medium|High|XHigh|Max)\)", raw_model, flags=re.I) or re.search(r"-(low|medium|high|xhigh|max)$", raw_model, flags=re.I)
        if matched:
            effort = matched.group(1).lower()
    quota = payload.get("quota") if isinstance(payload.get("quota"), dict) else {}
    rate_limits = {}
    for bucket_key, target_name in (("gemini-5h", "five_hour"), ("gemini-weekly", "seven_day")):
        bucket = quota.get(bucket_key)
        if not isinstance(bucket, dict) or bucket.get("remaining_fraction") is None:
            continue
        rem = bucket.get("remaining_fraction")
        if isinstance(rem, bool) or not isinstance(rem, (int, float)) or not math.isfinite(rem):
            continue
        used = round(max(0.0, min(100.0, (1.0 - float(rem)) * 100.0)), 2)
        reset_at = None
        if isinstance(bucket.get("reset_time"), str):
            parsed = timestamp(bucket["reset_time"])
            reset_at = int(parsed.timestamp()) if parsed else None
        if not reset_at and isinstance(bucket.get("reset_in_seconds"), (int, float)) and not isinstance(bucket.get("reset_in_seconds"), bool):
            secs = float(bucket["reset_in_seconds"])
            if math.isfinite(secs) and secs > 0:
                reset_at = int(now_ts + secs)
        rate_limits[target_name] = {"used_percentage": used, "resets_at": reset_at}
    agent_state = (payload.get("agent_state") or "").strip().lower() if isinstance(payload.get("agent_state"), str) else ""
    waiting = bool(payload.get("tool_confirmation_pending")) or agent_state == "reviewing"
    if waiting:
        task_state, stage, event_name = "waiting", "waiting-approval", "PermissionRequest"
    elif agent_state in ("working", "tool_use", "initializing", "authenticating"):
        task_state = "running"
        stage = "tool" if agent_state == "tool_use" else "thinking"
        event_name = "PreToolUse" if agent_state == "tool_use" else "UserPromptSubmit"
    elif agent_state == "error":
        task_state, stage, event_name = "ended", None, "StopFailure"
    else:
        task_state, stage, event_name = "completed", None, "Stop"
    subagents = payload.get("subagents") if isinstance(payload.get("subagents"), list) else []
    active_subs = sum(1 for item in subagents if isinstance(item, dict) and item.get("status") == "running")
    ctx = payload.get("context_window") if isinstance(payload.get("context_window"), dict) else {}
    cur = ctx.get("current_usage") if isinstance(ctx.get("current_usage"), dict) else {}
    token_usage = None
    in_t = number(cur.get("input_tokens") or ctx.get("total_input_tokens"))
    cr_t = number(cur.get("cache_read_input_tokens"))
    cw_t = number(cur.get("cache_creation_input_tokens"))
    out_t = number(ctx.get("total_output_tokens") or cur.get("output_tokens"))
    if in_t + cr_t + cw_t + out_t > 0:
        total_in = in_t + cr_t + cw_t
        token_usage = {
            "input_tokens": total_in,
            "cached_input_tokens": cr_t,
            "cache_write_input_tokens": cw_t,
            "output_tokens": out_t,
            "total_tokens": total_in + out_t
        }
    plan_tier = text(payload.get("plan_tier"), 40)
    email = payload.get("email")
    account_hash = digest("gemini-account", email.strip().lower()) if isinstance(email, str) and email.strip() else None
    auth_mode = gemini_authentication_type(gemini_home.expanduser())
    if auth_mode == "unknown":
        auth_mode = "oauth"
    bridge_dir = gemini_home.expanduser() / "codexbar-usage"
    bridge_dir.mkdir(parents=True, exist_ok=True, mode=0o700)
    latest_gemini_quota = format_quota_windows("gemini", rate_limits, now_ts)
    if latest_gemini_quota and account_hash:
        latest_gemini_quota["accountKey"] = account_hash
    should_write_signal = True
    accepted_quota = []
    try:
        entry = None
        if cid:
            entry = {
                "id": session_hash, "provider": "gemini", "state": task_state,
                "project": project_name or "未知", "modelName": raw_model or None,
                "effort": effort or None, "stage": stage, "eventName": event_name,
                "activeSubagentCount": active_subs, "pendingInputCount": number(payload.get("pending_input_count")),
                "hasBlockingInputRequest": waiting, "updatedAt": now_ts,
                "tokenUsage": token_usage, "planTier": plan_tier or None,
                "quotaFingerprint": encode(rate_limits) if rate_limits else ""
            }
        if entry or latest_gemini_quota or account_hash:
            should_write_signal = update_live_state_file(
                bridge_dir,
                session_hash if cid else "",
                entry,
                latest_quota=latest_gemini_quota,
                active_account=account_hash,
                raw_cid=cid,
                accepted_quota_out=accepted_quota
            )
    except (OSError, BlockingIOError):
        pass
    if accepted_quota and not accepted_quota[0]:
        rate_limits = {}
    if not should_write_signal and not rate_limits:
        return
    record = {"type": "codexbar_signal", "timestamp": now.isoformat(), "event": "statusline",
              "id": str(uuid.uuid4()), "session": session_hash, "auth": auth_mode,
              "project": project_name, "model": raw_model}
    if cid:
        record["activityState"] = task_state
    if plan_tier:
        record["planTier"] = plan_tier
    if account_hash:
        record["account"] = account_hash
    if rate_limits:
        record["rateLimits"] = rate_limits
    directory = bridge_dir / "signals"
    directory.mkdir(parents=True, exist_ok=True, mode=0o700)
    path = directory / (now.strftime("%Y-%m-%d") + ".jsonl")
    descriptor = os.open(path, os.O_WRONLY | os.O_APPEND | os.O_CREAT | os.O_NOFOLLOW, 0o600)
    try:
        lock_file(descriptor)
        os.write(descriptor, (encode(record) + "\n").encode())
    finally:
        os.close(descriptor)


class GeminiValuationLedger:
    """增量记录 Gemini 周限窗口与逐轮 Token, 支持单机与多节点汇总估值"""

    filename = "gemini-valuation-v1.sqlite"
    max_records = 60000

    def __init__(self, directory, gemini_home, budget, read_only=False):
        self.directory = directory
        self.home = gemini_home.expanduser()
        self.deadline = time.monotonic() + budget
        self.cutoff = time.time() - 70 * 86400
        if not read_only:
            directory.mkdir(parents=True, exist_ok=True, mode=0o700)
        uri = (directory / self.filename).resolve().as_uri() + "?mode=ro"
        self.connection = sqlite3.connect(uri, uri=True, timeout=2) if read_only else sqlite3.connect(str(directory / self.filename), timeout=2)
        version = self.connection.execute("PRAGMA user_version").fetchone()[0]
        if version not in (0, 1):
            self.connection.close()
            raise ValueError("不支持的 Gemini 价值统计缓存")
        if not read_only:
            # 保留旧版本的估值缓存, 新估值使用普通账本中已确认账号的请求
            self.connection.executescript("""
                PRAGMA journal_mode=WAL;
                PRAGMA user_version=1;
                CREATE TABLE IF NOT EXISTS files(path TEXT PRIMARY KEY, inode TEXT, offset INTEGER, state TEXT);
                CREATE TABLE IF NOT EXISTS usage(
                    id TEXT PRIMARY KEY, at REAL NOT NULL, model TEXT NOT NULL,
                    input INTEGER NOT NULL, cached INTEGER NOT NULL, cache_write INTEGER NOT NULL,
                    output INTEGER NOT NULL, auth TEXT NOT NULL, cid TEXT NOT NULL DEFAULT '');
                CREATE INDEX IF NOT EXISTS gemini_usage_at ON usage(at);
                CREATE TABLE IF NOT EXISTS samples(
                    id TEXT PRIMARY KEY, session TEXT NOT NULL, reset REAL NOT NULL,
                    at REAL NOT NULL, used REAL NOT NULL, plan TEXT, account TEXT);
                CREATE INDEX IF NOT EXISTS gemini_samples_reset ON samples(reset, at);
                CREATE TABLE IF NOT EXISTS meta(key TEXT PRIMARY KEY, value TEXT NOT NULL);
            """)
            usage_cols = {r[1] for r in self.connection.execute("PRAGMA table_info(usage)").fetchall()}
            if "cid" not in usage_cols:
                self.connection.execute("ALTER TABLE usage ADD COLUMN cid TEXT NOT NULL DEFAULT ''")
                self.connection.execute("DELETE FROM files")
                self.connection.commit()
            os.chmod(directory / self.filename, 0o600)
        metadata = dict(self.connection.execute("SELECT key, value FROM meta"))
        self.complete = metadata.get("complete") == "true"
        self.scanned_at = float(metadata.get("scannedAt", "0"))

    def scan(self, usage_collected=False):
        self.complete = True
        if not usage_collected:
            usage = Database(self.directory)
            try:
                collector = Collector(usage, self.home, self.home, ["gemini"],
                                      max(0, self.deadline - time.monotonic()), gemini_home=self.home)
                collector.collect()
                self.complete = collector.scan_complete
            finally:
                usage.connection.close()
        try:
            self.connection.execute("BEGIN IMMEDIATE")
            signals = self.home / "codexbar-usage/signals"
            if signals.is_dir() and not signals.is_symlink():
                for path in sorted(signals.glob("*.jsonl"), reverse=True):
                    if time.monotonic() >= self.deadline:
                        self.complete = False
                        break
                    self._scan_file(path)
            self.connection.execute("DELETE FROM samples WHERE at<?", (self.cutoff,))
            self.scanned_at = time.time()
            self.connection.executemany(
                "INSERT OR REPLACE INTO meta VALUES(?, ?)",
                [("complete", encode(self.complete)), ("scannedAt", str(self.scanned_at))]
            )
            self.connection.commit()
        except Exception:
            self.connection.rollback()
            raise

    def _scan_file(self, path):
        try:
            stat = path.lstat()
            if not S_ISREG(stat.st_mode) or stat.st_mtime < self.cutoff:
                return
            key = digest(str(path))
            inode = f"{stat.st_dev}:{stat.st_ino}"
            saved = self.connection.execute("SELECT inode, offset, state FROM files WHERE path=?", (key,)).fetchone()
            previous = json.loads(saved[2]) if saved else {}
            if saved and saved[0] == inode and saved[1] == stat.st_size and previous.get("mtime") == stat.st_mtime_ns:
                return
            with path.open("rb") as stream:
                prefix = hashlib.sha256(stream.read(min(256, saved[1] if saved else 256))).hexdigest()
                continuing = saved and saved[0] == inode and saved[1] < stat.st_size and previous.get("prefix") == prefix
                offset = saved[1] if continuing else 0
                state = previous if continuing else {"model": "gemini-4-carbon"}
                stream.seek(offset)
                while time.monotonic() < self.deadline:
                    pos = stream.tell()
                    line = stream.readline(MAX_LINE + 1)
                    if not line:
                        break
                    if len(line) > MAX_LINE:
                        while line and not line.endswith(b"\n") and time.monotonic() < self.deadline:
                            line = stream.readline(MAX_LINE + 1)
                        if not line or not line.endswith(b"\n"):
                            stream.seek(pos)
                            self.complete = False
                            break
                        continue
                    if not line.endswith(b"\n"):
                        stream.seek(pos)
                        break
                    try:
                        row = json.loads(line)
                        if isinstance(row, dict):
                            self._observe_signal(row, state)
                    except (ValueError, TypeError, AttributeError):
                        continue
                if stream.tell() < stat.st_size:
                    self.complete = False
                end_off = stream.tell()
                state["mtime"] = stat.st_mtime_ns
                stream.seek(0)
                state["prefix"] = hashlib.sha256(stream.read(min(256, end_off))).hexdigest()
                self.connection.execute("INSERT OR REPLACE INTO files VALUES(?, ?, ?, ?)", (key, inode, end_off, encode(state)))
        except OSError:
            self.complete = False

    def _observe_signal(self, row, state=None):
        if row.get("type") != "codexbar_signal" or row.get("event") != "statusline":
            return
        parsed = timestamp(row.get("timestamp"))
        if not parsed:
            return
        at = parsed.timestamp()
        if at < self.cutoff or at > time.time() + 60:
            return
        plan = text(row.get("planTier"), 40) or None
        if plan:
            self.connection.execute("INSERT OR REPLACE INTO meta VALUES('planTier', ?)", (plan,))
        limits = row.get("rateLimits")
        if not isinstance(limits, dict):
            return
        weekly = limits.get("seven_day")
        if not isinstance(weekly, dict):
            return
        reset = number(weekly.get("resets_at"))
        used = weekly.get("used_percentage")
        if not reset or isinstance(used, bool) or not isinstance(used, (int, float)) or not 0 <= used <= 100:
            return
        if not at - 60 <= reset <= at + 8 * 86400:
            return
        session = row.get("session") if isinstance(row.get("session"), str) and len(row.get("session")) == 64 else digest("gemini-session", "signal")
        account = row.get("account") if isinstance(row.get("account"), str) and len(row.get("account")) == 64 else None
        five = limits.get("five_hour")
        five_reset = number(five.get("resets_at")) if isinstance(five, dict) else 0
        if isinstance(state, dict):
            active_5h = state.setdefault("active5h", {})
            scope_key = account or session
            if five_reset > at:
                active_5h[scope_key] = float(five_reset)
                if len(active_5h) > 256:
                    for old_key in list(active_5h.keys())[:-256]:
                        active_5h.pop(old_key, None)
            elif not isinstance(five, dict):
                known_5h = float(active_5h.get(scope_key) or 0)
                if at < known_5h <= at + 6 * 3600:
                    return
        self._store_weekly_sample(session, at, reset, used, plan, account)

    def _store_weekly_sample(self, session, at, reset, used, plan, account):
        sample_id = digest("gemini-weekly-sample", session, at, reset, used)
        self.connection.execute(
            "INSERT OR IGNORE INTO samples VALUES(?, ?, ?, ?, ?, ?, ?)",
            (sample_id, session, float(reset), at, float(used), plan, account)
        )

    def record_active_quota(self, observation):
        if not isinstance(observation, dict):
            raise ValueError("本机 Gemini 额度回执无效")
        account = observation.get("accountKey")
        at = observation.get("observedAt")
        windows = observation.get("windows")
        if (observation.get("provider") != "gemini" or not isinstance(account, str) or not re.fullmatch("[0-9a-f]{64}", account)
                or type(at) not in (int, float) or not time.time() - 300 <= at <= time.time() + 2
                or not isinstance(windows, list) or not 1 <= len(windows) <= 2):
            raise ValueError("本机 Gemini 额度回执无效")
        clean = {}
        for item in windows:
            if not isinstance(item, dict):
                raise ValueError("Gemini 额度窗口无效")
            name, used, reset = item.get("name"), item.get("usedPercent"), item.get("resetsAt")
            if (name not in ("5h", "7d") or name in clean or type(used) not in (int, float) or not 0 <= used <= 100
                    or type(reset) not in (int, float) or not at < reset <= at + (8 * 86400 if name == "7d" else 6 * 3600)):
                raise ValueError("Gemini 额度窗口无效")
            clean[name] = {"name": name, "usedPercent": used, "resetsAt": reset}
        if "7d" not in clean:
            raise ValueError("缺少有效的 Gemini 周额度窗口")
        quota = {"provider": "gemini", "observedAt": at, "accountKey": account, "windows": list(clean.values())}
        bridge = self.home / "codexbar-usage"
        bridge.mkdir(parents=True, exist_ok=True, mode=0o700)

        def persist():
            # 主动回执提供账号在该时刻的证据, 不关联任一会话或生成 Token 记录
            key = "active:" + account
            weekly = clean["7d"]
            with self.connection:
                self._store_weekly_sample(key, at, weekly["resetsAt"], weekly["usedPercent"], None, account)
                self.connection.execute("DELETE FROM samples WHERE at<?", (self.cutoff,))

        return update_live_state_file(bridge, None, None, latest_quota=quota, active_account=account, persist_quota=persist)

    @staticmethod
    def without_transient_declines(rows, tolerance=3.0):
        # 按会话隔离状态栏重绘, 并以同窗口后续推进确认上游临时波动是否已恢复
        sessions = {}
        for row in rows:
            sessions.setdefault(row[0], []).append(row)
        fresh = []
        for samples in sessions.values():
            prev_used = None
            for sample in samples:
                if sample[3] != prev_used:
                    fresh.append((sample[2], sample[3]))
                    prev_used = sample[3]
        fresh.sort()
        suffix_max = [0.0] * len(fresh)
        running = -1.0
        for idx in range(len(fresh) - 1, -1, -1):
            if fresh[idx][1] > running:
                running = fresh[idx][1]
            suffix_max[idx] = running
        fresh_times = [item[0] for item in fresh]

        def post_max_at(ts):
            pos = bisect.bisect_left(fresh_times, ts)
            return suffix_max[pos] if pos < len(fresh_times) else -1.0

        cleaned = []
        for samples in sessions.values():
            session_high = -1.0
            for sample in samples:
                used = sample[3]
                if used >= session_high:
                    session_high = used
                    cleaned.append(sample)
                    continue
                future_peak = max(used, post_max_at(sample[2]))
                if session_high - future_peak > tolerance:
                    return rows, True
                if future_peak < session_high:
                    cleaned.append((sample[0], sample[1], sample[2], session_high))
        high = -1.0
        points = []
        for row in sorted(cleaned, key=lambda r: (r[2], r[3])):
            if row[3] >= high:
                high = row[3]
                if points and points[-1][2] == row[2]:
                    points[-1] = row
                else:
                    points.append(row)
        return points, False

    @staticmethod
    def short_reset_returns(rows):
        # 只有同一会话短暂离开原窗口并返回更高读数, 才能为单次恢复提供证据
        previous, before_switch, returned = {}, {}, {}
        for row in sorted(rows, key=lambda r: (r[2], r[1], r[3])):
            session, reset, at, used = row[:4]
            last = previous.get(session)
            if last and abs(last[1] - reset) > 2:
                before = before_switch.get(session)
                if (before and abs(before[1] - reset) <= 2 and 60 < last[1] - reset < 604800
                        and last[1] - 604800 <= before[2] < last[2] < at <= reset
                        and at - before[2] <= 300 and used > before[3]):
                    pair = (last[1], reset)
                    returned[pair] = max(used, returned.get(pair, -1.0))
                before_switch[session] = last
            previous[session] = row
        return returned

    @staticmethod
    def without_sandwiched_windows(windows, short_returns=None):
        def displaced(candidate):
            start = candidate["firstAt"]
            points = candidate.get("observations") or []
            if (candidate["decreased"] or not points
                    or any(point["used"] != candidate["firstUsed"] for point in points)):
                return False
            for earlier in windows:
                reset = earlier["resetsAt"]
                if (earlier["decreased"] or not 60 < candidate["resetsAt"] - reset < 604800
                        or not earlier["firstAt"] < start < reset):
                    continue
                obs = earlier["observations"]
                if not any(reset - 604800 <= p["at"] < start for p in obs):
                    continue
                peak = max(p["used"] for p in obs if reset - 604800 <= p["at"] <= start)
                if 0 < candidate["firstUsed"] < peak and 0 < candidate["lastAt"] - start <= 300 and any(
                    abs(alt - candidate["resetsAt"]) <= 2 and abs(origin - reset) <= 2 and resumed > peak
                    for (alt, origin), resumed in (short_returns or {}).items()
                ):
                    return True
                # 固定读数可跨天重绘, 从首次出现起核对原窗口在有效期内的两次实际推进
                advanced_at = None
                for point in obs:
                    if start < point["at"] <= reset and point["used"] > peak:
                        peak = point["used"]
                        if advanced_at is not None and point["at"] > advanced_at:
                            return True
                        advanced_at = point["at"]
            return False

        return [window for window in windows if not displaced(window)]

    def export(self, include_records=True):
        spans = []
        active, _, owners, known = load_gemini_account_context(
            self.home, ledger_path=self.directory / self.filename, spans_out=spans
        )
        samples = self.connection.execute(
            "SELECT session,reset,at,used,plan,account FROM samples ORDER BY reset,at,used").fetchall()
        if not active:
            tagged = [r for r in samples if isinstance(r[5], str) and re.fullmatch(r"[0-9a-f]{64}", r[5])]
            active = max(tagged, key=lambda r: r[2])[5] if tagged else None
        selected = [
            r for r in samples
            if active and (r[5] or resolve_gemini_record_account(r[0], r[2], None, owners, spans, active, known)) == active
        ]
        windows = self.without_sandwiched_windows(ValuationLedger.build_windows(
            [r[:4] for r in selected],
            decline_filter=self.without_transient_declines
        ), self.short_reset_returns(selected)) if selected else []
        plans = []
        retained = {window["resetsAt"] for window in windows}
        accepted = {reset for reset in {row[1] for row in selected} if reset in retained or any(abs(reset - allowed) <= 2 for allowed in retained)}
        for _, reset, at, _, plan, _ in sorted(selected, key=lambda r: r[2]):
            if reset in accepted and plan and (not plans or plans[-1]["plan"] != plan or abs(plans[-1]["resetsAt"] - reset) > 2):
                plans.append({"at": at, "resetsAt": reset, "plan": plan})
        records = []
        path = self.directory / "usage-v1.sqlite"
        if active and include_records and path.is_file():
            db = sqlite3.connect(path.resolve().as_uri() + "?mode=ro", uri=True, timeout=2)
            try:
                cutoff_day = dt.datetime.fromtimestamp(self.cutoff, dt.timezone.utc).date().isoformat()
                rows = db.execute("SELECT payload FROM records WHERE day>=? AND payload LIKE ? ORDER BY day DESC",
                                  (cutoff_day, '%"accountKey":"' + active + '"%'))
                for (raw,) in rows:
                    rec = json.loads(raw)
                    if (rec["provider"] == "gemini" and rec["kind"] == "usage" and rec["auth"] == "oauth"
                            and rec.get("subscriptionEligible", True) and rec.get("accountKey") == active and rec["observedAt"] >= self.cutoff):
                        records.append(gemini_value_record(rec))
            finally:
                db.close()
        records.sort(key=lambda r: (r["at"], r["id"]), reverse=True)
        return {"schema": 1, "ready": True, "complete": self.complete, "generatedAt": time.time(),
                "scannedAt": self.scanned_at, "accountKey": active, "accountScoped": True,
                "planTier": plans[-1]["plan"] if plans else None, "plans": plans[-500:],
                "windows": windows, "records": records[:self.max_records], "truncated": len(records) > self.max_records}


def gemini_value_record(record):
    return {"id": record["id"], "at": record["observedAt"], "model": record["model"],
            "tokens": {"input": record["input"], "cached": record["cacheRead"], "cacheWrite": record["cacheWrite"], "output": record["output"]}}


class ClaudeWeeklyLedger(ValuationLedger):
    """按文件续读状态栏, 同一会话的连续重绘只保存首末时间"""

    @staticmethod
    def file_key(path):
        return digest(str(path))

    def observe(self, row, state):
        if row.get("event") != "statusline":
            return
        limits = row.get("rateLimits")
        week = limits.get("seven_day") if isinstance(limits, dict) else None
        if not isinstance(week, dict):
            return
        date = timestamp(row.get("timestamp"))
        reset = number(week.get("resets_at"))
        used = week.get("used_percentage")
        if not date or type(used) not in (float, int) or not 0 <= used <= 100:
            return
        at = date.timestamp()
        if not self.cutoff <= at <= time.time() + 60 or not at - 60 <= reset <= at + 8 * 86400:
            return
        session = row.get("session")
        session = digest("claude-weekly", session) if isinstance(session, str) and session else "unknown"
        runs = state.setdefault("weeks", {}).setdefault(str(reset), {}).setdefault(session, [])
        if runs and runs[-1][2] == used and at >= runs[-1][1]:
            runs[-1][1] = at
        else:
            runs.append([at, at, used])

    @staticmethod
    def quota_reset_times(rows):
        # 同一会话重绘旧余额时只续原读数的时间, 不产生跨越清零点的新读数
        last_by_session = {}
        runs = []
        for session, _, at, used in rows:
            if last_by_session.get(session) == used and runs and runs[-1][2] != used:
                continue
            last_by_session[session] = used
            if runs and runs[-1][2] == used:
                runs[-1][1] = at
            else:
                runs.append([at, at, used])
        resets = []
        peak = 0
        for i, (at, last, used) in enumerate(runs):
            if used or peak <= 0:
                peak = max(peak, used)
                continue
            following = i + 1
            while following < len(runs) and runs[following][0] <= at + 120 and runs[following][2] < peak:
                following += 1
            if following < len(runs) and runs[following][0] <= at + 120:
                continue
            if last - at >= 120 or (i + 1 < len(runs) and 0 < runs[i + 1][2] < peak):
                resets.append(at)
                peak = 0
        return resets

    @classmethod
    def without_transient_declines(cls, rows):
        resets = cls.quota_reset_times(rows)
        if not resets:
            return cls.segment_rows(rows)
        segments = [[] for _ in range(len(resets) + 1)]
        last_by_session = {}
        for row in rows:
            session, _, at, used = row
            index = bisect.bisect_right(resets, at)
            previous = last_by_session.get(session)
            if previous is not None and previous[0] == used and previous[1] != index:
                continue
            last_by_session[session] = (used, index)
            segments[index].append(row)
        return [row for segment in segments for row in cls.segment_rows(segment)[0]], True

    @staticmethod
    def segment_rows(rows):
        sessions = {}
        for row in rows:
            sessions.setdefault(row[0], []).append(row)
        cleaned = []
        for samples in sessions.values():
            kept, decreased = ValuationLedger.without_transient_declines(samples)
            if decreased:
                return rows, True
            cleaned.extend(kept)
        # 各会话会反复绘制上次响应的额度, 相同重置时间只推进已观测的最高值
        high = -1
        points = []
        for row in sorted(cleaned, key=lambda r: (r[2], r[3])):
            if row[3] >= high:
                high = row[3]
                if points and points[-1][2] == row[2]:
                    points[-1] = row
                else:
                    points.append(row)
        return points, False

    def scan_signals(self):
        root = self.home / "codexbar-usage/signals"
        with self.connection:
            self.connection.execute("BEGIN IMMEDIATE")
            if root.is_dir() and not root.is_symlink():
                for path in sorted(root.glob("*.jsonl"), reverse=True):
                    if time.monotonic() >= self.deadline:
                        self.complete = False
                        break
                    try:
                        if S_ISREG(path.lstat().st_mode) and path.stat().st_mtime >= self.cutoff:
                            self.scan_file(path)
                    except OSError:
                        self.complete = False
            self.connection.execute("DELETE FROM files WHERE json_extract(state,'$.mtime') < ?", (int(self.cutoff * 1e9),))

    def weekly_windows(self):
        rows = []
        for (raw,) in self.connection.execute("SELECT state FROM files"):
            for reset, sessions in json.loads(raw).get("weeks", {}).items():
                for session, runs in sessions.items():
                    for first, last, used in runs:
                        if last >= self.cutoff:
                            if first != last and first >= self.cutoff:
                                rows.append((session, int(reset), first, used))
                            rows.append((session, int(reset), last, used))
        if not (self.home / "codexbar-usage/installation.json").is_file():
            week = clean_claude_snapshot(native_claude_cache(self.home).get("quota"), time.time()).get("seven_day")
            if week:
                rows.append(("ccline", week["resets_at"], week["observed_at"], week["used_percentage"]))
        return self.build_windows(sorted(rows, key=lambda r: (r[1], r[2], r[3])), preserve_resets=True)


def scan_claude_weekly_windows(claude_home, budget=4, directory=None):
    home = claude_home.expanduser().resolve()
    if directory is None:
        directory = state_directory()
    # 估值索引可从状态栏日志重建, 与旧统计库及不同 Claude 配置目录隔离
    ledger = ClaudeWeeklyLedger(directory, home, budget, "claude-weekly-" + digest(str(home))[:16] + ".sqlite")
    try:
        ledger.cutoff = time.time() - 70 * 86400
        ledger.scan_signals()
        return {"schema": 1, "generatedAt": time.time(), "complete": ledger.complete,
                "windows": ledger.weekly_windows() if ledger.complete else [], "records": []}
    finally:
        ledger.connection.close()


def bridge_input(args):
    raw = sys.stdin.buffer.read(MAX_LINE + 1)
    try:
        if len(raw) <= MAX_LINE:
            if args.command == "gemini-statusline":
                capture_gemini(raw, args.gemini_home)
            else:
                capture_claude(raw, args.claude_home, args.command == "claude-statusline")
    except (OSError, ValueError, TypeError):
        pass
    if args.command not in ("claude-statusline", "gemini-statusline"):
        return
    home = args.gemini_home if args.command == "gemini-statusline" else args.claude_home
    journal = home.expanduser() / "codexbar-usage/installation.json"
    try:
        previous = json.loads(journal.read_text()).get("originalStatusLine")
    except (OSError, ValueError):
        return
    if previous and isinstance(previous.get("command"), str):
        # 恢复原始 stdin 后替换包装器进程, 原命令保持自己的退出码和输出
        with tempfile.TemporaryFile() as stream:
            stream.write(raw)
            shutil.copyfileobj(sys.stdin.buffer, stream)
            stream.seek(0)
            os.dup2(stream.fileno(), sys.stdin.fileno())
            os.execl("/bin/sh", "sh", "-c", previous["command"])
    elif args.command == "claude-statusline":
        print("Claude Code")


def parser():
    result = argparse.ArgumentParser(description="CodexBar 本地日志统计, 不导出登录凭据")
    result.add_argument(
        "command",
        choices=(
            "collect", "valuation", "quota-history", "token-history", "gemini-valuation", "record-gemini-quota", "claude-valuation",
            "install-claude", "uninstall-claude", "claude-statusline", "claude-hook",
            "install-gemini", "uninstall-gemini", "gemini-statusline"
        )
    )
    result.add_argument("--state-dir", type=pathlib.Path)
    result.add_argument("--codex-home", type=pathlib.Path, default=pathlib.Path(os.environ.get("CODEX_HOME", str(pathlib.Path.home() / ".codex"))))
    result.add_argument("--codex-api-home", type=pathlib.Path, action="append", default=[], help="额外采集的 API 专用目录, 可重复指定")
    result.add_argument("--additional-dirs", default="[]", help="按渠道指定的附加数据目录 JSON 数组")
    result.add_argument("--claude-home", type=pathlib.Path, default=pathlib.Path(os.environ.get("CLAUDE_CONFIG_DIR", str(pathlib.Path.home() / ".claude"))))
    result.add_argument("--gemini-home", type=pathlib.Path, default=pathlib.Path(os.environ.get("GEMINI_CLI_HOME", str(pathlib.Path.home() / ".gemini/antigravity-cli"))))
    result.add_argument("--providers", default="codex,claude")
    result.add_argument("--epoch", default="")
    result.add_argument("--cursor", type=int, default=0)
    result.add_argument("--limit", type=int, default=1500)
    result.add_argument("--budget", type=float, default=20)
    result.add_argument("--skip-scan", action="store_true")
    result.add_argument("--no-hooks", action="store_true", help="仅桥接状态栏, 不注入生命周期 Hook")
    result.add_argument("--quiet", action="store_true", help="只更新本地统计, 不向标准输出导出数据")
    result.add_argument("--account-key", default="")
    result.add_argument("--include-auth-type", action="store_true", help="附带当前 Codex 凭据类型, 不输出凭据内容")
    return result


def default_source_state_dir(codex_home, claude_home, gemini_home):
    default_gemini = (pathlib.Path.home() / ".gemini/antigravity-cli").resolve()
    resolved_gemini = gemini_home.expanduser().resolve()
    if resolved_gemini == default_gemini:
        # 默认 Gemini 路径保持原有目录哈希, 避免已有本机与远端统计缓存重置
        return state_directory() / "sources" / digest(str(codex_home.expanduser().resolve()), str(claude_home.expanduser().resolve()))
    return state_directory() / "sources" / digest(
        str(codex_home.expanduser().resolve()),
        str(claude_home.expanduser().resolve()),
        str(resolved_gemini)
    )


def main():
    os.umask(0o077)
    args = parser().parse_args()
    if args.command in ("claude-statusline", "claude-hook", "gemini-statusline"):
        bridge_input(args)
        return
    if args.command in ("install-claude", "uninstall-claude"):
        configure_claude(args.claude_home, uninstall=args.command == "uninstall-claude", include_hooks=not args.no_hooks)
        print(encode({"ok": True}))
        return
    if args.command in ("install-gemini", "uninstall-gemini"):
        configure_gemini(args.gemini_home, uninstall=args.command == "uninstall-gemini")
        print(encode({"ok": True}))
        return
    providers = parse_providers(args.providers)
    if not 1 <= args.limit <= 3000 or not 0 < args.budget <= 60:
        raise ValueError("采集参数超出范围")
    directory = args.state_dir.expanduser() if args.state_dir else default_source_state_dir(args.codex_home, args.claude_home, args.gemini_home)
    if args.command == "record-gemini-quota":
        data = sys.stdin.buffer.read(4097)
        if len(data) > 4096:
            raise ValueError("本机 Gemini 额度回执过大")
        ledger = GeminiValuationLedger(directory, args.gemini_home, args.budget)
        try:
            print(encode(ledger.record_active_quota(json.loads(data))))
        finally:
            ledger.connection.close()
        return
    if args.command == "claude-valuation":
        if not args.quiet:
            print(encode(scan_claude_weekly_windows(args.claude_home, budget=min(8.0, args.budget), directory=directory)))
        return
    if args.command == "gemini-valuation":
        if args.skip_scan and not (directory / GeminiValuationLedger.filename).exists():
            if not args.quiet:
                print(encode({"schema": 1, "ready": False, "complete": False, "generatedAt": time.time(),
                              "scannedAt": 0, "planTier": None, "truncated": False, "windows": [], "plans": [], "records": []}))
            return
        ledger = GeminiValuationLedger(directory, args.gemini_home, args.budget, read_only=args.skip_scan)
        try:
            if not args.skip_scan:
                ledger.scan()
            if not args.quiet:
                print(encode(ledger.export()))
        finally:
            ledger.connection.close()
        return
    if args.command == "token-history":
        if not re.fullmatch("[0-9a-f]{64}", args.account_key):
            raise ValueError("账号摘要格式无效")
        if args.skip_scan and not (directory / TokenValueHistory.filename).exists():
            if not args.quiet:
                print(encode({"schema": 1, "ready": False, "complete": False, "generatedAt": time.time(), "scannedAt": 0,
                              "accountKey": codex_account_key(args.codex_home.expanduser()), "truncated": False,
                              "unattributedCount": 0, "records": []}))
            return
        ledger = TokenValueHistory(directory, args.codex_home.expanduser(), args.budget, read_only=args.skip_scan)
        try:
            if not args.skip_scan:
                ledger.scan()
            if not args.quiet:
                print(encode(ledger.export(args.account_key)))
        finally:
            ledger.connection.close()
        return
    if args.command == "quota-history":
        if args.account_key and not re.fullmatch("[0-9a-f]{64}", args.account_key):
            raise ValueError("账号摘要格式无效")
        if args.skip_scan and not (directory / "quota-history-v1.sqlite").exists():
            print(encode({"schema": 1, "ready": False, "complete": False, "generatedAt": time.time(),
                          "accountKey": codex_account_key(args.codex_home.expanduser()), "windows": [], "plans": [], "scannedAt": 0}))
            return
        ledger = SourceQuotaHistory(directory, args.codex_home.expanduser(), args.budget, read_only=args.skip_scan)
        try:
            if not args.skip_scan:
                ledger.scan()
            if not args.quiet:
                print(encode(ledger.export(args.account_key)))
        finally:
            ledger.connection.close()
        return
    if args.command == "valuation":
        ledger = ValuationLedger(directory, args.codex_home.expanduser(), args.budget)
        try:
            ledger.scan()
            print(encode(ledger.export()))
        finally:
            ledger.connection.close()
        return
    additional_dirs = parse_additional_dirs(args.additional_dirs)
    started = time.monotonic()
    database = Database(directory, writable=not args.skip_scan)
    try:
        collector = Collector(database, args.codex_home.expanduser(), args.claude_home.expanduser(), providers, args.budget,
                              gemini_home=args.gemini_home.expanduser(), codex_api_homes=args.codex_api_home,
                              additional_dirs=additional_dirs)
        if not args.skip_scan:
            collector.collect()
        if not args.quiet:
            output = database.export(args.epoch, args.cursor, args.limit, providers)
            if args.include_auth_type and "codex" in providers:
                output["currentCodexAuthentication"] = "unknown" if collector.extra_homes["codex"] else codex_authentication_type(args.codex_home.expanduser())
            print(encode(output))
    finally:
        database.connection.close()
    remaining = min(10, args.budget - (time.monotonic() - started))
    if not args.skip_scan and "codex" in providers and remaining > 0.1:
        try:
            ledger = SourceQuotaHistory(directory, args.codex_home.expanduser(), remaining)
            try:
                ledger.scan()
            finally:
                ledger.connection.close()
        except (OSError, ValueError, sqlite3.Error):
            print("CodexBar: 额度历史缓存更新失败, 日志统计已保存", file=sys.stderr)
    remaining = min(8, args.budget - (time.monotonic() - started))
    if not args.skip_scan and "gemini" in providers and remaining > 0.1:
        try:
            ledger = GeminiValuationLedger(directory, args.gemini_home, remaining)
            try:
                ledger.scan(usage_collected=True)
            finally:
                ledger.connection.close()
        except (OSError, ValueError, sqlite3.Error):
            print("CodexBar: Gemini 价值缓存更新失败, 日志统计已保存", file=sys.stderr)


if __name__ == "__main__":
    try:
        main()
    except BridgeConfigurationError as error:
        print("CodexBar: " + str(error), file=sys.stderr)
        sys.exit(1)
    except (OSError, ValueError, sqlite3.Error):
        if len(sys.argv) > 1 and sys.argv[1] in ("claude-statusline", "claude-hook", "gemini-statusline"):
            sys.exit(0)
        print("统计采集失败, 请检查目录权限与数据库状态", file=sys.stderr)
        sys.exit(1)

#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""CodexBar 通用无 Hook 探针客户端, 自动探测本机工具并签名上报"""

import argparse
import base64
import hashlib
import hmac
import json
import math
import os
import pathlib
import platform
import plistlib
import re
import secrets
import shutil
import shlex
import signal
import sqlite3
import ssl
import subprocess
import sys
import threading
import time
import types
import urllib.error
import urllib.parse
import urllib.request
import zlib

PROBE_VERSION = "2.6.1"
VALID_PROVIDERS = ("codex", "claude", "gemini")


def derive_signing_key(raw_token):
    return hashlib.sha256(("codexbar-probe-v1:" + raw_token.strip()).encode()).hexdigest()


def sign_request(signing_key, node_id, timestamp_str, nonce, body_bytes):
    body_hash = hashlib.sha256(body_bytes).hexdigest()
    message = f"{node_id}\n{timestamp_str}\n{nonce}\n{body_hash}".encode()
    return hmac.new(signing_key.encode(), message, hashlib.sha256).hexdigest()


def probe_module(name, embedded):
    module = types.ModuleType(name)
    if isinstance(embedded, str) and embedded:
        source = embedded.encode("utf-8")
    else:
        source = pathlib.Path(__file__).with_name(name + ".py").read_bytes()
    module.__file__ = str(pathlib.Path(__file__).with_name(name + ".py"))
    module.CODEXBAR_SCRIPT_SOURCE = source
    exec(compile(source, module.__file__, "exec"), module.__dict__)
    return module


def load_collector_module():
    return probe_module("UsageCollector", globals().get("EMBEDDED_USAGE_COLLECTOR"))


def config_directory():
    if sys.platform == "win32":
        return pathlib.Path(os.environ["LOCALAPPDATA"]) / "CodexBarProbe"
    base = pathlib.Path(os.environ.get("XDG_CONFIG_HOME", str(pathlib.Path.home() / ".config")))
    return base / "codexbar-probe"


def probe_state_directory():
    if sys.platform == "win32":
        return config_directory() / "state"
    base = pathlib.Path(os.environ.get("XDG_STATE_HOME", str(pathlib.Path.home() / ".local/state")))
    return base / "codexbar-probe"


def probe_share_directory():
    if sys.platform == "win32":
        return config_directory()
    base = pathlib.Path(os.environ.get("XDG_DATA_HOME", str(pathlib.Path.home() / ".local/share")))
    return base / "codexbar-probe"


def default_homes():
    home = pathlib.Path.home()
    return {
        "codex": pathlib.Path(os.environ.get("CODEX_HOME", str(home / ".codex"))).expanduser(),
        "claude": pathlib.Path(os.environ.get("CLAUDE_CONFIG_DIR", str(home / ".claude"))).expanduser(),
        "gemini": pathlib.Path(os.environ.get("GEMINI_CLI_HOME", str(home / ".gemini/antigravity-cli"))).expanduser()
    }


def configured_codex_api_homes(config_path, primary):
    # 独立配置不会被旧探针保存中枢设置时覆盖
    path = config_path.with_suffix(".api-homes.json")
    try:
        if not path.is_file():
            return ()
        with path.open("rb") as stream:
            raw = stream.read(65537)
        if len(raw) > 65536:
            raise ValueError
        values = json.loads(raw)
        if not isinstance(values, list):
            raise ValueError
    except FileNotFoundError:
        return ()
    except (OSError, ValueError, RecursionError):
        print("CodexBarProbe: 无法读取 API 专用目录列表, 本轮只使用主目录", file=sys.stderr)
        return ()
    try:
        seen = {primary.resolve()}
    except (OSError, RuntimeError, ValueError):
        seen = {primary}
    homes = []
    for value in values:
        try:
            if not isinstance(value, str) or not (value.startswith("~/") or pathlib.Path(value).is_absolute()):
                raise ValueError
            home = pathlib.Path(value).expanduser().resolve()
        except (OSError, RuntimeError, ValueError):
            print("CodexBarProbe: 已跳过无效的 API 专用目录", file=sys.stderr)
            continue
        if home not in seen:
            seen.add(home)
            homes.append(home)
    return tuple(homes)


def primary_homes(config):
    homes = default_homes()
    for provider in VALID_PROVIDERS:
        custom = config.get(provider + "Home")
        if isinstance(custom, str) and custom.strip():
            homes[provider] = pathlib.Path(custom).expanduser()
    return homes


def read_additional_dirs(config_path, homes, collector):
    try:
        path = config_path.with_suffix(".dirs.json")
        if path.is_symlink() or (path.exists() and not path.is_file()):
            raise ValueError("附加数据目录配置需要普通文件")
        with path.open("rb") as stream:
            raw = stream.read(128 * 1024 + 1)
        if len(raw) > 128 * 1024:
            raise ValueError("附加数据目录配置过大")
        return collector.parse_additional_dirs(raw.decode("utf-8"))
    except FileNotFoundError:
        # 旧探针仅支持 Codex API 专用目录, 未显式配置新列表时继承旧设置
        return [dict(provider="codex", path=str(path), isAPIOnly=True)
                for path in configured_codex_api_homes(config_path, homes["codex"])]


def directory_config_stamp(config_path):
    stamps = []
    for suffix in (".dirs.json", ".api-homes.json"):
        try:
            stat = config_path.with_suffix(suffix).stat()
            stamps.append((stat.st_ino, stat.st_mtime_ns, stat.st_size))
        except FileNotFoundError:
            stamps.append(None)
    return tuple(stamps)


def provider_home_exists(provider, home):
    if provider == "codex":
        return ((home / "sessions").is_dir() or (home / "archived_sessions").is_dir()
                or (home / "auth.json").is_file() or (home / "config.toml").is_file()
                or (home / "app-server-control/app-server-control.sock").is_socket())
    if provider == "claude":
        return (home / "projects").is_dir() or (home / "settings.json").is_file() or (home / "sessions").is_dir()
    return ((home / "brain").is_dir() or (home / "settings.json").is_file()
            or (home / "installation_id").is_file() or (home / "conversation_summaries.db").is_file())


def detect_installed_providers(roots):
    found = []
    for provider, paths in roots.items():
        for path in paths:
            try:
                if provider_home_exists(provider, path):
                    found.append(provider)
                    break
            except OSError:
                continue
    return found


def directory_roots(homes, extra_homes):
    return {provider: (homes[provider], *(path for path, _ in extra_homes[provider])) for provider in VALID_PROVIDERS}


def reconcile_directory_bridges(collector, homes, additional_dirs, enabled, bridge, previous_homes=None, previous_dirs=None):
    if sys.platform == "win32":
        return
    roots = directory_roots(homes, collector.additional_home_paths(homes, additional_dirs))
    old_roots = {}
    if previous_homes is not None:
        old_roots = directory_roots(previous_homes, collector.additional_home_paths(previous_homes, previous_dirs or []))
    failed = set()
    for provider in ("claude", "gemini"):
        current = {path.resolve() for path in roots[provider]}
        for path in dict.fromkeys((*roots[provider], *old_roots.get(provider, ()))):
            try:
                should_install = bridge and provider in enabled and path.resolve() in current and provider_home_exists(provider, path)
                if not should_install and not (path / "codexbar-usage/installation.json").is_file():
                    continue
                if provider == "claude":
                    collector.configure_claude(path, uninstall=not should_install, include_hooks=False)
                else:
                    collector.configure_gemini(path, uninstall=not should_install)
            except (OSError, ValueError, RuntimeError):
                failed.add(provider)
    if failed:
        raise collector.BridgeConfigurationError("请检查 " + ", ".join(sorted(failed)) + " 数据目录的状态栏配置和权限")


def pid_alive(pid):
    # Windows 上 os.kill(pid, 0) 会终止目标进程
    if sys.platform == "win32" or not isinstance(pid, int) or pid <= 1:
        return False
    try:
        os.kill(pid, 0)
        return True
    except PermissionError:
        return True
    except OSError:
        return False


def session_time(value, now):
    if type(value) not in (int, float) or not math.isfinite(value):
        return None
    seconds = value / 1000 if value > 1e11 else value
    return seconds if 0 < seconds <= now + 2 else None


def cached_codex_tasks(codex_home, collector_mod, now):
    state = pathlib.Path.home() / ".local/state/codexbar-shared-codex"
    manifest = pathlib.Path.home() / ".local/share/codexbar-shared-codex/installation.json"
    conn = None
    try:
        if manifest.is_file():
            config = json.loads(manifest.read_bytes())
            if pathlib.Path(config["codexHome"]).resolve() != codex_home.resolve():
                return None
            state = pathlib.Path(config["stateDirectory"])
        db = state / "shared-activity-v1.sqlite"
        if not db.is_file() or db.is_symlink():
            return None
        conn = sqlite3.connect(db.resolve().as_uri() + "?mode=ro", uri=True, timeout=0.2)
        meta = conn.execute("SELECT 1 FROM sqlite_master WHERE type='table' AND name='history_meta'").fetchone()
        home = conn.execute("SELECT value FROM history_meta WHERE key='codexHomeKey'").fetchone() if meta else None
        if home and home[0] != collector_mod.digest("codex-home", str(codex_home.resolve())):
            return None
        if not home and not manifest.is_file() and codex_home.resolve() != (pathlib.Path.home() / ".codex").resolve():
            return None
        row = conn.execute("SELECT payload,saved FROM state WHERE id=1").fetchone()
        if row:
            frame = json.loads(row[0])
            if frame.get("backend") == "sharedCodex" and isinstance(frame.get("tasks"), list):
                tasks = [t for t in frame["tasks"] if isinstance(t, dict) and t.get("provider") == "codex"]
                return tasks, frame.get("sourceAvailable") is True and 0 <= now - row[1] <= 75
    except (OSError, sqlite3.Error, ValueError, KeyError, TypeError):
        pass
    finally:
        if conn is not None:
            conn.close()
    return None


def claude_worker_pids(home):
    folder = home / "sessions"
    pids = set()
    try:
        if folder.is_symlink():
            return pids
        with os.scandir(folder) as entries:
            for index, entry in enumerate(entries):
                if index >= 2048:
                    break
                if not re.fullmatch(r"[1-9][0-9]{0,9}\.json", entry.name) or not entry.is_file(follow_symlinks=False):
                    continue
                try:
                    if entry.stat(follow_symlinks=False).st_size > 16384:
                        continue
                    worker = json.loads(pathlib.Path(entry.path).read_bytes())
                    pid = int(entry.name[:-5])
                    if isinstance(worker, dict) and worker.get("pid") == pid and worker.get("sessionId") and not worker.get("spare"):
                        pids.add(pid)
                except (OSError, ValueError, RecursionError):
                    continue
    except OSError:
        pass
    return pids


def linux_exec_files(pids, proc):
    todo = [(pid, None) for pid in pids]
    seen = set()
    while todo and len(seen) < 256:
        pid, parent = todo.pop()
        if pid in seen:
            continue
        folder = proc / str(pid)
        try:
            if folder.stat().st_uid != os.getuid():
                continue
            comm = (folder / "comm").read_text().strip()
            if parent is None:
                if comm not in ("claude", "claude.exe"):
                    continue
            elif int((folder / "stat").read_text().rsplit(")", 1)[1].split()[1]) != parent:
                continue
        except (OSError, IndexError, ValueError):
            continue
        seen.add(pid)
        if comm in ("codex", "codex-exec"):
            try:
                with os.scandir(folder / "fd") as entries:
                    for i, fd in enumerate(entries):
                        if i >= 1024:
                            break
                        try:
                            yield os.readlink(fd.path)
                        except OSError:
                            continue
            except OSError:
                pass
        # Linux 逐线程登记子进程, 仅访问已确认 Claude 工作进程的后代
        try:
            with os.scandir(folder / "task") as threads:
                for i, thread in enumerate(threads):
                    if i >= 128:
                        break
                    try:
                        with (pathlib.Path(thread.path) / "children").open("rb") as stream:
                            todo.extend((int(n), pid) for n in stream.read(8192).split() if n.isdigit() and 0 < len(n) <= 10)
                    except OSError:
                        continue
        except OSError:
            continue


def mac_exec_files(pids):
    # comm 只读可执行文件名, 避免将 Claude 交给命令的正文读入进程快照
    try:
        rows = subprocess.check_output(["/bin/ps", "-U", str(os.getuid()), "-o", "pid=,ppid=,comm="],
                                       stderr=subprocess.DEVNULL, timeout=2).splitlines()
        parents, commands = {}, {}
        for row in rows:
            fields = row.split(None, 2)
            if len(fields) == 3 and fields[0].isdigit() and fields[1].isdigit():
                pid = int(fields[0])
                parents[pid], commands[pid] = int(fields[1]), os.fsdecode(fields[2])
        roots = {pid for pid in pids if pathlib.Path(commands.get(pid, "")).name in ("claude", "claude.exe")
                 or "/claude/versions/" in commands.get(pid, "")}
        targets = []
        for pid, exe in commands.items():
            if pathlib.Path(exe).name not in ("codex", "codex-exec"):
                continue
            ancestor = pid
            for _ in range(64):
                ancestor = parents.get(ancestor)
                if ancestor in roots:
                    targets.append(str(pid))
                    break
                if not ancestor or ancestor <= 1:
                    break
        if not targets:
            return []
        result = subprocess.run(["/usr/sbin/lsof", "-nP", "-w", "-a", "-p", ",".join(targets[:64]), "-Fn"],
                                stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, timeout=2, check=False)
        return [os.fsdecode(line[1:]) for line in result.stdout.splitlines() if line.startswith(b"n/")]
    except (OSError, subprocess.SubprocessError):
        return []


CODEX_VALUED_OPTIONS = frozenset((
    "-c", "--config", "--enable", "--disable", "--remote", "--remote-auth-token-env",
    "--env", "-i", "--image", "-m", "--model", "--local-provider", "-p", "--profile",
    "-s", "--sandbox", "-C", "--cd", "--add-dir", "-a", "--ask-for-approval"
))
CODEX_NON_TUI_SUBCOMMANDS = frozenset((
    "app-server", "exec", "e", "review", "login", "logout", "mcp", "plugin",
    "remote-control", "app", "completion", "update", "doctor", "sandbox", "debug",
    "execpolicy", "apply", "a", "queue", "archive", "delete", "migrate-rollouts",
    "migrate-nfs-db", "unarchive", "cloud", "cloud-tasks", "responses-api-proxy",
    "stdio-to-uds", "exec-server", "features", "tcp-tunnel", "help"
))
STANDALONE_TUI_SOURCES = frozenset(("cli", "vscode", "appServer"))


def is_standalone_tui_argv(argv):
    if not argv:
        return False
    index = 1
    first_positional = None
    while index < len(argv):
        token = argv[index]
        if token == "--":
            break
        if token == "--managed-daemon":
            return False
        if token.startswith("-"):
            if token in CODEX_VALUED_OPTIONS:
                index += 2
                continue
            index += 1
            continue
        if first_positional is None:
            first_positional = token
        index += 1
    return first_positional not in CODEX_NON_TUI_SUBCOMMANDS


def is_standalone_tui_source(source):
    if not isinstance(source, str):
        return False
    if source in STANDALONE_TUI_SOURCES:
        return True
    if source.startswith("{"):
        try:
            parsed = json.loads(source)
        except ValueError:
            return False
        return isinstance(parsed, dict) and "custom" in parsed and "subagent" not in parsed and "subAgent" not in parsed
    return False


def codex_subagent_parent(source):
    if not isinstance(source, str) or not source.startswith("{"):
        return None
    try:
        parsed = json.loads(source)
    except ValueError:
        return None
    if not isinstance(parsed, dict):
        return None
    subagent = parsed.get("subagent", parsed.get("subAgent"))
    if not isinstance(subagent, dict) or subagent.get("other") == "guardian":
        return None
    spawned = subagent.get("thread_spawn", subagent.get("threadSpawn"))
    if not isinstance(spawned, dict):
        return None
    parent = spawned.get("parent_thread_id", spawned.get("parentThreadId"))
    return parent if isinstance(parent, str) and parent else None


def filter_codex_rollouts(codex_home, names):
    folder = codex_home.resolve() / "sessions"
    result = set()
    for name in names:
        if not name.startswith(str(folder) + os.sep) or not name.endswith(".jsonl"):
            continue
        path = pathlib.Path(name)
        try:
            if path.name.startswith("rollout-") and path.resolve() == path and path.is_relative_to(folder) and path.is_file():
                result.add(path)
                if len(result) >= 128:
                    break
        except (OSError, RuntimeError):
            continue
    return result


def linux_standalone_tui_files(proc):
    uid = os.getuid()
    matched = 0
    try:
        with os.scandir(proc) as entries:
            for entry in entries:
                if matched >= 64:
                    break
                if not entry.name.isdigit():
                    continue
                folder = pathlib.Path(entry.path)
                try:
                    if folder.stat().st_uid != uid:
                        continue
                    if (folder / "comm").read_text().strip() != "codex":
                        continue
                    # 共享后台和 IDE app-server 没有控制终端, 仅检查带控制终端的交互进程
                    tty_nr = int((folder / "stat").read_text().rsplit(")", 1)[1].split()[4])
                    if tty_nr == 0:
                        continue
                    with (folder / "cmdline").open("rb") as stream:
                        raw = stream.read(4096)
                    if not raw:
                        continue
                    argv = [part.decode("utf-8", "replace") for part in raw.rstrip(b"\x00").split(b"\x00")]
                    if not is_standalone_tui_argv(argv):
                        continue
                except (OSError, IndexError, ValueError):
                    continue
                matched += 1
                try:
                    with os.scandir(folder / "fd") as fds:
                        for i, fd in enumerate(fds):
                            if i >= 1024:
                                break
                            try:
                                yield os.readlink(fd.path)
                            except OSError:
                                continue
                except OSError:
                    continue
    except OSError:
        return


def mac_standalone_tui_files():
    # comm 只读可执行文件名, 避免将命令行正文读入进程快照
    try:
        rows = subprocess.check_output(["/bin/ps", "-U", str(os.getuid()), "-o", "pid=,tty=,comm="],
                                       stderr=subprocess.DEVNULL, timeout=2).splitlines()
        targets = []
        for row in rows:
            fields = row.split(None, 2)
            if len(fields) != 3 or not fields[0].isdigit():
                continue
            tty = os.fsdecode(fields[1])
            exe = os.fsdecode(fields[2])
            if tty in ("??", "?", "-", "") or pathlib.Path(exe).name != "codex":
                continue
            targets.append(os.fsdecode(fields[0]))
        if not targets:
            return []
        result = subprocess.run(["/usr/sbin/lsof", "-nP", "-w", "-a", "-p", ",".join(targets[:64]), "-Fn"],
                                stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, timeout=2, check=False)
        grouped = {}
        current = None
        for line in result.stdout.splitlines():
            if line.startswith(b"p"):
                current = os.fsdecode(line[1:])
                grouped.setdefault(current, [])
            elif line.startswith(b"n/") and current is not None:
                grouped[current].append(os.fsdecode(line[1:]))
        files = []
        for paths in grouped.values():
            if any("/app-server-control/" in p or p.endswith("/app-server-control") for p in paths):
                continue
            files.extend(paths)
        return files
    except (OSError, subprocess.SubprocessError):
        return []


def owned_standalone_tui_rollouts(codex_home, proc_root=None):
    if proc_root is not None or sys.platform.startswith("linux"):
        names = linux_standalone_tui_files(proc_root or pathlib.Path("/proc"))
    elif sys.platform == "darwin":
        names = mac_standalone_tui_files()
    else:
        return set()
    return filter_codex_rollouts(codex_home, names)


def claude_exec_files(claude_homes, proc_root=None):
    pids = set()
    for home in claude_homes:
        pids.update(claude_worker_pids(home))
    if pids and (proc_root is not None or sys.platform.startswith("linux")):
        return linux_exec_files(pids, proc_root or pathlib.Path("/proc"))
    if pids and sys.platform == "darwin":
        return mac_exec_files(pids)
    return ()


def owned_exec_rollouts(codex_home, claude_home, proc_root=None, names=None):
    if names is None:
        names = claude_exec_files((claude_home,), proc_root)
    return filter_codex_rollouts(codex_home, names)


def resolve_root_thread(connection, thread, source_predicate, cache):
    seen = set()
    current = thread
    while current and current not in seen and len(seen) < 16:
        seen.add(current)
        if current not in cache:
            row = connection.execute("SELECT source FROM threads WHERE id=?", (current,)).fetchone()
            cache[current] = row[0] if row else None
        source = cache[current]
        if source_predicate(source):
            return current
        current = codex_subagent_parent(source)
    return None


def native_fast_mode(path, turn, offset):
    # 独立终端没有共享后台的设置通知, 只核对原生轮次起点前紧邻的设置
    if type(offset) is not int or offset <= 0 or path.is_symlink() or not path.is_file():
        return None
    try:
        with path.open("rb") as stream:
            size = min(offset, 32768)
            stream.seek(offset - size)
            before = stream.read(size).rstrip(b"\r\n").rsplit(b"\n", 1)[-1]
            started = json.loads(stream.readline(8192)).get("payload", {})
        if started.get("type") != "task_started" or started.get("turn_id") != turn:
            return None
        event = json.loads(before)
        payload = event.get("payload", {})
        if event.get("type") == "event_msg" and payload.get("type") == "thread_settings_applied":
            settings = payload.get("thread_settings")
            if isinstance(settings, dict) and "service_tier" in settings:
                return settings["service_tier"] in ("fast", "priority", "ultrafast")
    except (OSError, ValueError, AttributeError, OverflowError, RecursionError):
        pass
    return None


def native_codex_turns(home, owned, previous, source_predicate, fold_subagents=False):
    paths = {path: [] for path in owned}
    for (path, turn), (row, _) in previous.items():
        if row["state"] in ("running", "unknown"):
            paths.setdefault(path, []).append(turn)
    state, history = home / "state_5.sqlite", home / "thread_history_1.sqlite"
    if not paths or any(db.is_symlink() or not db.is_file() for db in (state, history)):
        return
    connection = None
    try:
        connection = sqlite3.connect(state.as_uri() + "?mode=ro", uri=True, timeout=0.1)
        connection.execute("PRAGMA query_only=ON")
        connection.execute("PRAGMA trusted_schema=OFF")
        connection.execute("ATTACH DATABASE ? AS history", (history.as_uri() + "?mode=ro",))
        has_offset = any(row[1] == "rollout_byte_offset" for row in connection.execute("PRAGMA history.table_info(thread_turns)"))
        offset = "rollout_byte_offset" if has_offset else "NULL"
        sql = f"SELECT turn_id,status,started_at,completed_at,{offset} FROM history.thread_turns WHERE thread_id=?"
        entries = []
        source_cache = {}
        active_children = {}
        child_paths = {}
        for path, prior in paths.items():
            match = re.search(r"([0-9a-f]{8}(?:-[0-9a-f]{4}){3}-[0-9a-f]{12})\.jsonl$", path.name, re.I)
            if not match:
                continue
            thread = match[1]
            row = connection.execute("SELECT source,cwd,model,reasoning_effort FROM threads WHERE id=? AND rollout_path=?",
                                     (thread, str(path))).fetchone()
            if not row:
                continue
            source = row[0]
            source_cache[thread] = source
            if source_predicate(source):
                entries.append((path, thread, row[1:], prior))
            elif fold_subagents and path in owned:
                parent = codex_subagent_parent(source)
                if parent:
                    newest = connection.execute(sql + " ORDER BY rollout_ordinal DESC LIMIT 1", (thread,)).fetchone()
                    if newest and newest[1] == "inProgress":
                        root = resolve_root_thread(connection, parent, source_predicate, source_cache)
                        if root:
                            active_children.setdefault(root, set()).add(thread)
                            child_paths.setdefault(root, []).append(path)
        for path, thread, meta, prior in entries:
            children = len(active_children.get(thread, ()))
            extra_paths = child_paths.get(thread, ())
            newest = connection.execute(sql + " ORDER BY rollout_ordinal DESC LIMIT 1", (thread,)).fetchone() if path in owned else None
            if newest:
                seen = previous.get((path, newest[0]))
                fast = seen[0].get("fastMode") if seen else None
                if not seen and newest[1] == "inProgress":
                    fast = native_fast_mode(path, newest[0], newest[4])
                yield path, thread, (*meta, fast), newest[:4], True, children, extra_paths
            for turn in prior:
                if newest and newest[0] == turn:
                    continue
                # 即使进程已退出, 也只核对先前亲眼观察到的那一轮
                record = connection.execute(sql + " AND turn_id=?", (thread, turn)).fetchone()
                if record:
                    yield path, thread, (*meta, None), record[:4], False, 0, ()
    except (OSError, sqlite3.Error):
        pass
    finally:
        if connection:
            connection.close()


def native_exec_turns(home, owned, previous):
    for path, thread, meta, record, held, _, _ in native_codex_turns(home, owned, previous, lambda source: source == "exec"):
        yield path, thread, meta, record, held


def rollout_progress_time(paths, now):
    latest = None
    for path in paths:
        try:
            mt = session_time(path.stat().st_mtime, now)
        except OSError:
            continue
        if mt is not None:
            clamped = min(mt, now)
            latest = clamped if latest is None else max(latest, clamped)
    return latest


class ClaudeCodexExecTracker:
    def __init__(self):
        self.tasks = {}
        self.lookup = None

    def read(self, codex_home, claude_home, collector, now):
        owned = (self.lookup or owned_exec_rollouts)(codex_home, claude_home)
        result = {}
        for path, thread, meta, record, held in native_exec_turns(codex_home, owned, self.tasks):
            turn, status, started, ended = record
            if not isinstance(turn, str) or not turn or len(turn) > 128:
                continue
            key = (path, turn)
            previous = self.tasks.get(key)
            active = status == "inProgress" and held
            terminal = status in ("completed", "interrupted", "failed")
            if not active and not (previous and terminal):
                continue
            start = session_time(started, now)
            ended_at = session_time(ended, now)
            if terminal and ended_at is None and previous[0]["state"] in ("completed", "ended"):
                ended_at = previous[0]["updatedAt"]
            begin = start or (previous[0]["startedAt"] if previous else now)
            updated = max(begin, rollout_progress_time((path,), now) or begin) if active else (ended_at or now)
            if terminal and now - updated >= 600:
                continue
            task_id = hashlib.sha256("\0".join(("codex", thread, turn)).encode()).hexdigest()
            row = dict(id=task_id, provider="codex", project=collector.text(pathlib.Path(meta[0]).name, 100) if isinstance(meta[0], str) and meta[0] else "Codex",
                       state="running" if active else "completed" if status == "completed" else "ended",
                       stage="processing" if active else "unknown", startedAt=min(begin, updated), updatedAt=updated,
                       lifecycleComplete=start is not None, eventName="SharedProgress" if active else "Stop")
            if model := collector.text(meta[1], 100):
                row["modelName"] = model
            if effort := collector.text(meta[2], 40):
                row["effort"] = effort
            if meta[3] is not None:
                row["fastMode"] = meta[3]
            result[key] = (row, now)
        for key, (row, last_seen) in self.tasks.items():
            if key in result:
                continue
            if row["state"] in ("completed", "ended") and now - row["updatedAt"] < 600:
                result[key] = (row, last_seen)
            elif row["state"] in ("running", "unknown") and now - last_seen < 60:
                stale = dict(row, state="unknown", stage="unknown", lifecycleComplete=False)
                stale.pop("activeSubagentCount", None)
                result[key] = (stale, last_seen)
        if len(result) > 200:
            result = dict(sorted(result.items(), key=lambda x: (x[1][0]["state"] == "running", x[1][1]), reverse=True)[:200])
        self.tasks = result
        return [row for row, _ in result.values()]


class StandaloneCodexTuiTracker:
    def __init__(self):
        self.tasks = {}

    def read(self, codex_home, collector, now):
        owned = owned_standalone_tui_rollouts(codex_home)
        result = {}
        for path, thread, meta, record, held, children, extra_paths in native_codex_turns(
            codex_home, owned, self.tasks, is_standalone_tui_source, fold_subagents=True
        ):
            turn, status, started, ended = record
            if not isinstance(turn, str) or not turn or len(turn) > 128:
                continue
            key = (path, turn)
            previous = self.tasks.get(key)
            active = status == "inProgress" and held
            terminal = status in ("completed", "interrupted", "failed")
            if not active and not (previous and terminal):
                continue
            start = session_time(started, now)
            ended_at = session_time(ended, now)
            if terminal and ended_at is None and previous[0]["state"] in ("completed", "ended"):
                ended_at = previous[0]["updatedAt"]
            begin = start or (previous[0]["startedAt"] if previous else now)
            if active:
                prev_updated = min(previous[0]["updatedAt"], now) if previous else begin
                progress = rollout_progress_time((path, *extra_paths), now)
                updated = max(begin, prev_updated, progress if progress is not None else begin)
            else:
                updated = max(begin, ended_at or now)
            if terminal and now - updated >= 600:
                continue
            task_id = hashlib.sha256("\0".join(("codex", thread, turn)).encode()).hexdigest()
            protection_id = hashlib.sha256("\0".join(("CodexBar.ActivityProtection.v1", "turn", thread, turn)).encode()).hexdigest()
            row = dict(id=task_id, provider="codex", project=collector.text(pathlib.Path(meta[0]).name, 100) if isinstance(meta[0], str) and meta[0] else "Codex",
                       state="running" if active else "completed" if status == "completed" else "ended",
                       stage="processing" if active else "unknown", startedAt=min(begin, updated), updatedAt=updated,
                       lifecycleComplete=start is not None,
                       eventName="SubagentStart" if active and children else "SharedProgress" if active else "Stop",
                       protectionIdentifier=protection_id)
            if active and children:
                row["activeSubagentCount"] = min(children, 1000)
            if model := collector.text(meta[1], 100):
                row["modelName"] = model
            if effort := collector.text(meta[2], 40):
                row["effort"] = effort
            if meta[3] is not None:
                row["fastMode"] = meta[3]
            result[key] = (row, now)
        for key, (row, last_seen) in self.tasks.items():
            if key in result:
                continue
            if row["state"] in ("completed", "ended") and now - row["updatedAt"] < 600:
                result[key] = (row, last_seen)
            elif row["state"] in ("running", "unknown") and now - last_seen < 60:
                stale = dict(row, state="unknown", stage="unknown", lifecycleComplete=False)
                stale.pop("activeSubagentCount", None)
                result[key] = (stale, last_seen)
        if len(result) > 200:
            result = dict(sorted(result.items(), key=lambda x: (x[1][0]["state"] == "running", x[1][1]), reverse=True)[:200])
        self.tasks = result
        return [row for row, _ in result.values()]


def unconfirmed_codex_tasks(tasks, now):
    return [dict(t, state="unknown", stage="unknown", hasBlockingInputRequest=False, lifecycleComplete=False)
            if t["state"] in ("running", "waiting") else t
            for t in tasks if t["updatedAt"] >= now - 86400]


class CodexProbeSession:
    def __init__(self, pending_events=None):
        self.shared = None
        self.rpc = None
        self.observer = None
        self.next_check = 0
        self.retry_at = 0
        self.last_tasks = []
        self.last_snapshot = []
        self.pending_events = {} if pending_events is None else pending_events
        self.exec_tracker = ClaudeCodexExecTracker()
        self.exec_at = 0
        self.exec_tasks = []
        self.tui_tracker = StandaloneCodexTuiTracker()
        self.tui_at = 0
        self.tui_tasks = []

    def close(self):
        if self.rpc:
            self.rpc.close()
        self.rpc = self.observer = None
        self.next_check = 0

    def read(self, home, collector, now, claude_home=None):
        try:
            self.last_snapshot = self.collect_tasks(home, collector, now, claude_home)
        except (OSError, ValueError, RuntimeError, sqlite3.Error):
            self.close()
            self.last_snapshot = unconfirmed_codex_tasks(self.last_snapshot, now)
        return self.last_snapshot

    def collect_tasks(self, home, collector, now, claude_home):
        shared = self.read_shared(home, collector, now)
        clock = time.monotonic()
        resolved = home.resolve()
        if claude_home is None:
            self.exec_tracker.tasks.clear()
            self.exec_tasks = []
            self.exec_at = 0
        elif clock >= self.exec_at:
            self.exec_tasks = self.exec_tracker.read(resolved, claude_home, collector, now)
            self.exec_at = clock + 5
        if clock >= self.tui_at:
            self.tui_tasks = self.tui_tracker.read(resolved, collector, now)
            self.tui_at = clock + 5
        found = {task["id"]: task for task in self.exec_tasks}
        for task in self.tui_tasks:
            if task["id"] not in found or task["state"] != "unknown":
                found[task["id"]] = task
        for task in shared:
            if task["id"] not in found or task["state"] != "unknown":
                found[task["id"]] = task
        return list(found.values())

    def read_shared(self, home, collector, now):
        cached = cached_codex_tasks(home, collector, now)
        if cached is not None:
            tasks, healthy = cached
            if healthy:
                self.close()
                self.retry_at = 0
                self.last_tasks = tasks
                return tasks
            if not self.last_tasks:
                self.last_tasks = tasks
        clock = time.monotonic()
        endpoint = home / "app-server-control/app-server-control.sock"
        # 官方控制端点可以是符号链接, WebSocket 会核对目标确为当前用户的 Unix socket
        if clock >= self.retry_at and endpoint.is_socket():
            if self.shared is None:
                self.shared = probe_module("SharedCodexCollector", globals().get("EMBEDDED_SHARED_CODEX"))
            graph = None
            try:
                if self.rpc is None:
                    graph = self.shared.TaskGraph()
                    self.rpc = self.shared.RPC(str(endpoint), graph.consume)
                    self.rpc.initialize()
                    self.observer = self.shared.Observer(self.rpc, graph)
                graph = self.observer.graph
                for _ in range(128):
                    message = self.rpc.transport.receive(0)
                    if not message:
                        break
                    graph.consume(message)
                if clock >= self.next_check:
                    self.observer.reconcile()
                    self.next_check = clock + 5
                self.last_tasks = graph.tasks(now)
                return self.last_tasks
            except (self.shared.CollectorError, OSError, ValueError):
                self.close()
                self.retry_at = clock + 5
            finally:
                # 即使随后收到断线也保留本轮已观察到的审批和中断
                if graph is not None and graph.events:
                    for value in graph.events.values():
                        record = collector.Collector.shared_codex_record(value)
                        if record is None:
                            continue
                        if len(self.pending_events) >= 4096 and record["id"] not in self.pending_events:
                            print("CodexBarProbe: 待写入的 Codex 事件已满, 部分新事件未能保留", file=sys.stderr)
                            break
                        self.pending_events.setdefault(record["id"], record)
                    graph.events.clear()
        else:
            self.close()
        # 连接中断只撤销运行状态的可信度, 后台恢复后再按真实轮次对账
        return unconfirmed_codex_tasks(self.last_tasks, now)


def read_codex_live_tasks(codex_home, collector_mod, now_ts):
    reader = CodexProbeSession()
    try:
        return reader.read(codex_home, collector_mod, now_ts)
    finally:
        reader.close()


def read_live_state(home_dir):
    live_path = home_dir / "codexbar-usage/live-state.json"
    if not live_path.is_file() or live_path.is_symlink():
        return {}
    try:
        raw = json.loads(live_path.read_text())
        return raw if isinstance(raw, dict) else {}
    except (OSError, ValueError):
        return {}


def read_live_quota(home_dir, provider, state=None):
    raw = read_live_state(home_dir) if state is None else state
    quota = raw.get("latestQuota")
    if isinstance(quota, dict) and quota.get("provider") == provider and isinstance(quota.get("windows"), list) and quota["windows"]:
        if provider == "gemini" and raw.get("activeAccount") and quota.get("accountKey") != raw["activeAccount"]:
            return None
        return quota
    return None


def merge_quotas_with_live(exported_quotas, homes, enabled, collector_mod, now_ts, gemini_state=None):
    by_provider = {q["provider"]: q for q in (exported_quotas or []) if isinstance(q, dict) and q.get("provider")}
    for provider in ("claude", "gemini"):
        if provider not in enabled:
            continue
        if provider == "gemini":
            if gemini_state is None:
                gemini_state = read_live_state(homes[provider])
            active = gemini_state.get("activeAccount")
            if active and by_provider.get(provider, {}).get("accountKey") != active:
                by_provider.pop(provider, None)
        live_q = (collector_mod.read_claude_live_quota(homes[provider]) if provider == "claude"
                  else read_live_quota(homes[provider], provider, gemini_state))
        if not live_q:
            continue
        prev_q = by_provider.get(provider, {})
        switched = provider == "gemini" and live_q.get("accountKey") and live_q.get("accountKey") != prev_q.get("accountKey")
        if provider == "claude":
            merged = collector_mod.merge_claude_quota(live_q, prev_q, now_ts, live=True)
            if merged:
                by_provider[provider] = merged
        elif not prev_q or switched or collector_mod.prefer_quota(live_q, prev_q, now_ts):
            by_provider[provider] = live_q
    return list(by_provider.values())


def claude_transcript(home, session):
    projects = home / "projects"
    if not projects.is_dir() or projects.is_symlink():
        return None
    try:
        with os.scandir(projects) as entries:
            for entry in entries:
                if entry.is_dir(follow_symlinks=False):
                    path = pathlib.Path(entry.path) / (session + ".jsonl")
                    if not path.is_symlink() and path.is_file():
                        return path
    except OSError:
        pass
    return None


def claude_timestamp(value, collector, now):
    date = collector.timestamp(value) if isinstance(value, str) else None
    return session_time(date.timestamp() if date else value, now)


def clock_lines(stream, start, end):
    if start:
        stream.seek(start - 1)
        if stream.read(1) != b"\n":
            stream.readline(end - start)
    offset = stream.tell()
    data = stream.read(end - offset)
    complete = data.rfind(b"\n") + 1
    return data[:complete].splitlines(), offset + complete


def claude_job_boundary(home, worker, state, memo, collector, now):
    job = worker.get("job") if worker else None
    if not isinstance(job, str) or not re.fullmatch(r"[A-Za-z0-9_-]{1,128}", job):
        return 0, None
    folder = home / "jobs" / job
    path = folder / "timeline.jsonl"
    if folder.parent.is_symlink() or folder.is_symlink() or path.is_symlink() or not path.is_file():
        return 0, None
    try:
        with path.open("rb") as stream:
            st = os.fstat(stream.fileno())
            signature = [st.st_dev, st.st_ino, st.st_size, st.st_mtime_ns]
            saved = memo.get("job", {})
            if saved.get("signature") != signature:
                start = max(0, st.st_size - 128 * 1024)
                groups = []
                for line in clock_lines(stream, start, st.st_size)[0]:
                    try:
                        row = json.loads(line)
                        at = claude_timestamp(row.get("at"), collector, now)
                        kind = row.get("state")
                    except (ValueError, AttributeError, OverflowError):
                        continue
                    if not at:
                        continue
                    phase = "done" if kind in ("done", "failed", "cancelled", "stopped") else "work" if kind in ("running", "working", "blocked") else "unknown"
                    if not groups or groups[-1][0] != phase:
                        groups.append([phase, at])
                saved = memo["job"] = {"signature": signature, "groups": groups[-4:], "whole": not start and len(groups) <= 4}
        groups = saved["groups"]
        if groups and groups[-1][0] == "done":
            if state not in ("completed", "ended"):
                return groups[-1][1], None
            groups = groups[:-1]
        if groups and groups[-1][0] == "work":
            if len(groups) >= 2 and groups[-2][0] == "done":
                return groups[-2][1], groups[-1][1]
            if len(groups) == 1 and saved["whole"]:
                return 0, groups[-1][1]
    except OSError:
        pass
    return 0, None


def claude_task_notice(value):
    if not isinstance(value, str) or not value.startswith("<task-notification>"):
        return None
    header = value[:2048].split("<summary>", 1)[0]
    task = re.search(r"<task-id>([A-Za-z0-9_-]{1,128})</task-id>", header)
    if task and re.search(r"<status>(completed|failed|killed|stopped|cancelled)</status>", header):
        return hashlib.sha256(task[1].encode()).hexdigest()
    return None


def finish_claude_tasks(text, at, clock, pending, queued, enqueue=False):
    if not isinstance(text, str) or not text.startswith("<task-notification>"):
        return
    for notice in text[:16384].split("<task-notification>")[1:]:
        task = claude_task_notice("<task-notification>" + notice)
        if not task:
            continue
        # 短命令可能先写完成通知再写工具回执, 只在当前会话的计时边界内保留摘要
        finished = clock.setdefault("finished", {})
        if task not in finished:
            if len(finished) >= 128:
                del finished[next(iter(finished))]
            finished[task] = at
        started = pending.pop(task, None)
        if started:
            clock["shellEndedAt"] = max(clock.get("shellEndedAt", 0), at)
        if not enqueue:
            queued.discard(task)
        elif started is not None:
            queued.add(task)
            clock["closedAt"] = None


def advance_claude_clock(row, at, clock, pending, queued):
    typ = row.get("type")
    msg = row.get("message")
    if typ == "queue-operation":
        operation = row.get("operation")
        if operation in ("enqueue", "remove"):
            finish_claude_tasks(row.get("content"), at, clock, pending, queued, enqueue=operation == "enqueue")
        return
    if typ == "attachment":
        attachment = row.get("attachment")
        if isinstance(attachment, dict) and attachment.get("type") == "queued_command":
            origin = attachment.get("origin")
            if isinstance(origin, dict) and origin.get("kind") == "task-notification":
                finish_claude_tasks(attachment.get("prompt"), at, clock, pending, queued)
        return
    # 迟到的通知可以核销自己的任务, 不能重开或关闭当前轮次
    late = at < clock.get("last", 0)
    if late and (typ != "user" or isinstance(row.get("toolUseResult"), dict)):
        return
    turn_ended = typ == "system" and row.get("subtype") == "turn_duration"
    # 结构化输出失败也结束本轮计时, 任务状态仍由原生会话和后台任务决定
    assistant_ended = typ == "assistant" and isinstance(msg, dict) and msg.get("stop_reason") in (
        "end_turn", "stop_sequence", "schema_enforcement_failed")
    if turn_ended or assistant_ended:
        if not pending and not queued and not row.get("pendingBackgroundAgentCount"):
            clock["closedAt"] = at
        elif row.get("pendingBackgroundAgentCount"):
            clock["closedAt"] = None
        return
    if typ != "user":
        return
    result = row.get("toolUseResult")
    if isinstance(result, dict):
        task = result.get("backgroundTaskId") or (result.get("agentId") if result.get("isAsync") is True else None)
        if isinstance(task, str) and re.fullmatch(r"[A-Za-z0-9_-]{1,128}", task):
            key = hashlib.sha256(task.encode()).hexdigest()
            finished = clock.get("finished", {}).get(key)
            if finished is not None:
                if result.get("backgroundTaskId"):
                    clock["shellEndedAt"] = max(clock.get("shellEndedAt", 0), finished)
                return
            if len(pending) + len(queued) < 128:
                # 仅保留任务摘要和 shell 启动时间, 异步子 Agent 不作为 shell 证据
                pending[key] = at if result.get("backgroundTaskId") else 0
            else:
                clock["certain"] = False
            clock["closedAt"] = None
        return
    if not isinstance(msg, dict) or row.get("isMeta") or row.get("isCompactSummary"):
        return
    content = msg.get("content")
    blocks = content if isinstance(content, list) else []
    if any(isinstance(b, dict) and b.get("type") == "tool_result" for b in blocks):
        return
    origin = row.get("origin") or {}
    kind = origin.get("kind") if isinstance(origin, dict) else None
    notification = kind == "task-notification" or row.get("turnOrigin") == "task_notification"
    if notification:
        texts = [content] if isinstance(content, str) else [b.get("text") for b in blocks if isinstance(b, dict)]
        for text in texts:
            finish_claude_tasks(text, at, clock, pending, queued)
    elif (row.get("promptSource") == "system" or kind not in (None, "human") or row.get("turnOrigin") not in (None, "human")
          or not (isinstance(content, str) and content or any(isinstance(b, dict) and b.get("type") in ("text", "image", "document") for b in blocks))):
        return
    if late:
        return
    # 主回复和后台任务均已结束后, 下一条输入才开启新的计时
    if clock["closedAt"] is not None:
        clock["start"] = at
    clock["closedAt"] = None


def claude_run_metadata(path, session, fence, memo, collector, now, remaining):
    if path is None:
        return {}
    try:
        with path.open("rb") as stream:
            stat = os.fstat(stream.fileno())
            identity = [stat.st_dev, stat.st_ino]
            clock = memo.get("transcript", {})
            same = clock.get("file") == identity and clock.get("fence") == fence
            if same and clock["size"] == stat.st_size and clock["mtime"] == stat.st_mtime_ns:
                return clock
            budget = 2 * 1024 * 1024
            append = same and clock["size"] < stat.st_size and stat.st_size - clock["offset"] <= budget
            if append:
                stream.seek(max(0, clock["offset"] - 128))
                append = hashlib.sha256(stream.read(min(128, clock["offset"]))).hexdigest() == clock["anchor"]
            if append:
                start = clock["offset"]
            else:
                start = max(0, stat.st_size - budget)
                clock = {"file": identity, "fence": fence, "certain": start == 0, "start": None,
                         "closedAt": 0, "pending": {}, "queued": [], "model": None, "last": 0}
            if stat.st_size - start > remaining[0]:
                return {}
            remaining[0] -= stat.st_size - start
            stream.seek(0)
            lines, offset = clock_lines(stream, start, stat.st_size)
            pending, queued = dict(clock["pending"]), set(clock["queued"])
            for line in lines:
                if not any(tag in line for tag in (b'"user"', b'"turn_duration"', b'"queue-operation"', b'"queued_command"', b'"model"', b'"stop_reason"')):
                    continue
                try:
                    row = json.loads(line)
                except (ValueError, RecursionError):
                    clock["certain"] = False
                    continue
                if not isinstance(row, dict) or row.get("isSidechain") or row.get("sessionId", session) != session:
                    continue
                msg = row.get("message")
                model = (msg.get("model") if isinstance(msg, dict) else None) or row.get("model")
                if isinstance(model, str) and model and not model.startswith("<"):
                    clock["model"] = collector.text(model, 100)
                at = claude_timestamp(row.get("timestamp"), collector, now)
                if not at:
                    continue
                clock["last"] = max(clock["last"], at)
                if at <= fence:
                    clock["certain"] = True
                else:
                    advance_claude_clock(row, at, clock, pending, queued)
            stream.seek(max(0, offset - 128))
            anchor = hashlib.sha256(stream.read(min(128, offset))).hexdigest()
            clock.update(pending=pending, queued=sorted(queued), offset=offset, anchor=anchor, size=stat.st_size, mtime=stat.st_mtime_ns)
            memo["transcript"] = clock
            return clock
    except OSError:
        return {}


def read_claude_live_tasks(claude_home, collector_mod, now_ts, clocks=None):
    clocks = {} if clocks is None else clocks
    remaining = [8 * 1024 * 1024]
    tasks_by_id = {}
    live_path = claude_home / "codexbar-usage/live-state.json"
    if live_path.is_file() and not live_path.is_symlink():
        try:
            raw = json.loads(live_path.read_text())
            for sid, item in (raw.get("tasks") or {}).items():
                if isinstance(item, dict) and len(sid) == 64 and now_ts - float(item.get("updatedAt", 0)) < 3600:
                    tasks_by_id[sid] = dict(item)
        except (OSError, ValueError):
            pass
    sessions_dir = claude_home / "sessions"
    active_sessions = {}
    if sessions_dir.is_dir() and not sessions_dir.is_symlink():
        try:
            for entry in os.scandir(sessions_dir):
                if not re.fullmatch(r"[1-9][0-9]{0,9}\.json", entry.name) or entry.is_symlink():
                    continue
                try:
                    info = json.loads(pathlib.Path(entry.path).read_text())
                except (OSError, ValueError):
                    continue
                if not isinstance(info, dict) or info.get("spare"):
                    continue
                pid = info.get("pid")
                sid_raw = info.get("sessionId")
                status = info.get("status")
                if not isinstance(sid_raw, str) or not re.fullmatch(r"[A-Za-z0-9_-]{1,128}", sid_raw) or pid != int(entry.name[:-5]) or not pid_alive(pid):
                    continue
                sid = collector_mod.digest("claude-session", sid_raw)
                cwd = info.get("cwd")
                proj = pathlib.PurePath(cwd.rstrip("/")).name if isinstance(cwd, str) and cwd.strip() else ""
                changed = session_time(info.get("statusUpdatedAt"), now_ts)
                previous = active_sessions.get(sid)
                if previous and (previous["changedAt"] or 0) >= (changed or 0):
                    continue
                active_sessions[sid] = {
                    "status": status,
                    "rawSid": sid_raw,
                    "job": info.get("jobId"),
                    "project": collector_mod.text(proj, 100),
                    "startedAt": session_time(info.get("startedAt"), now_ts),
                    "changedAt": changed
                }
        except OSError:
            pass
    result = []
    seen = set(tasks_by_id) | set(active_sessions)
    for old in clocks.keys() - seen:
        del clocks[old]
    for sid in sorted(seen):
        base = tasks_by_id.get(sid, {})
        proc_info = active_sessions.get(sid)
        proc_status = proc_info["status"] if proc_info else None
        updated = session_time(base.get("updatedAt"), now_ts)
        changed = proc_info["changedAt"] if proc_info else None
        started = session_time(base.get("startedAt"), now_ts) or (proc_info and proc_info["startedAt"])
        memo = clocks.setdefault(sid, {}) if sid in clocks or len(clocks) < 64 else {}
        if proc_status == "idle" and changed:
            if memo.get("idle") and memo["idle"] < changed:
                memo["fence"] = memo["idle"]
        elif proc_status in ("busy", "shell") and memo.get("idle"):
            memo["fence"] = memo["idle"]
        if proc_status == "idle":
            # 主回复空闲时仍可能有后台命令, 核对转录后再提交完成时间
            updated = changed or (updated if base.get("state") in ("completed", "ended") else None)
            state, stage, event_name = "completed", None, "Stop"
        elif proc_status in ("shell", "busy"):
            updated = max(filter(None, (updated, changed, started)), default=memo.setdefault("firstSeen", now_ts))
            if proc_status == "shell":
                state, stage, event_name = "running", "background-shell", "BackgroundShell"
            else:
                state, stage, event_name = "running", "thinking", "UserPromptSubmit"
        else:
            if updated is None:
                continue
            age = now_ts - updated
            state = base.get("state")
            # 旧状态栏每次重绘都会写入 running, 只有工具阶段或生命周期事件能单独证明任务
            if state == "running" and not base.get("stage") and base.get("eventName") in (None, "", "statusline"):
                continue
            if state in ("running", "waiting") and age <= 45:
                stage, event_name = base.get("stage"), base.get("eventName")
            elif state in ("completed", "ended") and age < 600:
                stage, event_name = None, "Stop"
            elif state in ("running", "waiting", "unknown") and age <= 900:
                state, stage, event_name = "unknown", None, None
            else:
                continue
        base_proj = collector_mod.text(base.get("project") or "", 100)
        proc_proj = proc_info["project"] if proc_info else ""
        if proc_proj and (not base_proj or base_proj in ("未知", "tmp", "Claude")):
            chosen_proj = proc_proj
        else:
            chosen_proj = base_proj or proc_proj or "Claude"
        boundary, native_start = claude_job_boundary(claude_home, proc_info, state, memo, collector_mod, now_ts)
        fence = max(boundary, memo.get("fence", 0))
        path = claude_transcript(claude_home, proc_info["rawSid"]) if proc_info else None
        evidence = claude_run_metadata(path, proc_info["rawSid"], fence, memo, collector_mod, now_ts, remaining) if proc_info else {}
        if proc_status == "idle":
            # 旧进程遗留的未配对记录不能让重新打开的会话持续防睡眠
            birth = proc_info["startedAt"]
            shell = max(evidence.get("pending", {}).values(), default=0)
            if birth and shell >= birth:
                state, stage, event_name = "running", "background-shell", "BackgroundShell"
                updated = max(updated or 0, evidence["last"])
            else:
                ended = evidence.get("shellEndedAt", 0)
                if birth and ended >= birth:
                    updated = max(updated or 0, ended)
                if not updated or now_ts - updated >= 600:
                    continue
                memo["idle"] = changed = updated
        if updated is None:
            continue
        started = min(started or updated, updated)
        run_start = evidence.get("start") if evidence.get("certain") else None
        ended_at = evidence.get("closedAt")
        active = state in ("running", "waiting")
        if active and ended_at is not None:
            run_start = None
        if (run_start is None and native_start and native_start > fence and native_start >= (proc_info.get("startedAt") or 0)
                and not (active and ended_at and native_start <= ended_at)):
            run_start = native_start
        if active and run_start is not None:
            updated = max(updated, run_start)
        precise = run_start is not None and run_start <= updated
        if precise:
            started = run_start
        model_name = collector_mod.text(base.get("modelName") or "", 100) or evidence.get("model")

        row = {
            "id": sid,
            "provider": "claude",
            "lifecycleComplete": precise,
            "state": state,
            "project": chosen_proj,
            "startedAt": started,
            "updatedAt": updated,
            "stateChangedAt": changed or session_time(base.get("stateChangedAt"), now_ts) or started,
            "modelName": model_name
        }
        if state == "running":
            # 状态栏重绘不代表进展, 原生会话只采信状态变化和转录事件
            if proc_status in ("busy", "shell", "idle"):
                progress = max(proc_info["startedAt"] or 0, changed or 0, run_start or 0, evidence.get("last", 0))
                row["lastProgressAt"] = progress or memo["firstSeen"]
            else:
                row["lastProgressAt"] = updated
        if stage:
            row["stage"] = stage
        if event_name:
            row["eventName"] = event_name
        if base.get("effort") in ("low", "medium", "high", "xhigh", "max"):
            row["effort"] = base["effort"]
        if isinstance(base.get("fastMode"), bool):
            row["fastMode"] = base["fastMode"]
        if isinstance(base.get("tokenUsage"), dict):
            row["tokenUsage"] = base["tokenUsage"]
        result.append(row)
    return result[:120]


def read_gemini_default_model(gemini_home, collector_mod):
    settings_path = gemini_home / "settings.json"
    if settings_path.is_file() and not settings_path.is_symlink():
        try:
            data = json.loads(settings_path.read_text())
            if isinstance(data, dict) and isinstance(data.get("model"), str) and data["model"].strip():
                return collector_mod.text(data["model"].strip(), 100)
        except (OSError, ValueError):
            pass
    return None


def parse_gemini_effort(model_text):
    if not model_text:
        return None
    m = re.search(r"\((Low|Medium|High|XHigh|Max)\)", model_text, flags=re.I) or re.search(r"-(low|medium|high|xhigh|max)$", model_text, flags=re.I)
    return m.group(1).lower() if m else None


def read_gemini_transcript_tail(gemini_home, cid, collector_mod):
    if not cid:
        return None
    candidates = [
        gemini_home / "brain" / cid / ".system_generated/logs/transcript.jsonl",
        pathlib.Path.home() / ".gemini/antigravity/brain" / cid / ".system_generated/logs/transcript.jsonl"
    ]
    tp = next((p for p in candidates if p.is_file() and not p.is_symlink()), None)
    if tp is None:
        return None
    try:
        st = tp.stat()
        mtime = float(st.st_mtime)
        size = st.st_size
        first_ts = None
        last_model = None
        last_tokens = None
        in_flight = False
        with tp.open("rb") as f:
            head_line = f.readline(8192)
            if head_line.endswith(b"\n"):
                try:
                    h_obj = json.loads(head_line)
                    parsed_f = collector_mod.timestamp(h_obj.get("created_at")) if isinstance(h_obj, dict) else None
                    if parsed_f:
                        first_ts = parsed_f.timestamp()
                except ValueError:
                    pass
            f.seek(max(0, size - 65536))
            if size > 65536:
                f.readline()
            for raw_line in f:
                if not raw_line.endswith(b"\n"):
                    in_flight = True
                    continue
                try:
                    obj = json.loads(raw_line)
                except ValueError:
                    continue
                if not isinstance(obj, dict):
                    continue
                otype = obj.get("type")
                if otype == "USER_INPUT":
                    content = obj.get("content") or ""
                    if "<USER_SETTINGS_CHANGE>" in content and "Model Selection" in content:
                        m_sw = collector_mod.GEMINI_SWITCH_RE.search(content)
                        if m_sw:
                            last_model = collector_mod.text(m_sw.group(2).strip(), 100)
                    if obj.get("source") == "USER_EXPLICIT":
                        in_flight = True
                elif otype == "GENERIC":
                    in_flight = True
                elif otype == "PLANNER_RESPONSE":
                    if isinstance(obj.get("model"), str) and obj["model"].strip():
                        last_model = collector_mod.text(obj["model"].strip(), 100)
                    in_t = collector_mod.number(obj.get("input_tokens"))
                    cr_t = collector_mod.number(obj.get("cache_read_tokens"))
                    cw_t = collector_mod.number(obj.get("cache_creation_tokens"))
                    out_t = collector_mod.number(obj.get("output_tokens"))
                    if in_t + cr_t + cw_t + out_t > 0:
                        tot_in = in_t + cr_t + cw_t
                        last_tokens = {
                            "input_tokens": tot_in,
                            "cached_input_tokens": cr_t,
                            "cache_write_input_tokens": cw_t,
                            "output_tokens": out_t,
                            "total_tokens": tot_in + out_t
                        }
                    tcs = obj.get("tool_calls")
                    in_flight = bool(isinstance(tcs, list) and len(tcs) > 0)
        return {
            "mtime": mtime,
            "startedAt": first_ts or mtime,
            "modelName": last_model,
            "effort": parse_gemini_effort(last_model),
            "tokenUsage": last_tokens,
            "inFlight": in_flight
        }
    except OSError:
        return None


def read_gemini_live_tasks(gemini_home, collector_mod, now_ts, observed=None):
    tasks_by_id = {}
    live_path = gemini_home / "codexbar-usage/live-state.json"
    if live_path.is_file() and not live_path.is_symlink():
        try:
            raw = json.loads(live_path.read_text())
            for sid, item in (raw.get("tasks") or {}).items():
                if isinstance(item, dict) and len(sid) == 64 and now_ts - float(item.get("updatedAt", 0)) < 3600:
                    tasks_by_id[sid] = dict(item)
        except (OSError, ValueError):
            pass
    default_model = read_gemini_default_model(gemini_home, collector_mod)
    meta_map = collector_mod.load_gemini_metadata(gemini_home)
    db_path = gemini_home / "conversation_summaries.db"
    db_states = {}
    if db_path.is_file() and not db_path.is_symlink():
        conn = None
        try:
            conn = sqlite3.connect(db_path.resolve().as_uri() + "?mode=ro", uri=True, timeout=1.5)
            conn.execute("PRAGMA query_only=ON")
            conn.execute("PRAGMA trusted_schema=OFF")
            rows = conn.execute(
                "SELECT conversation_id, workspace_uris, status, parent_conversation_id, last_modified_time "
                "FROM conversation_summaries ORDER BY last_modified_time DESC LIMIT 60"
            ).fetchall()
            for cid, uris, status, parent_id, mod_time in rows:
                if not isinstance(cid, str) or not cid or parent_id:
                    continue
                sid = collector_mod.digest("gemini-session", cid)
                parsed_mod = collector_mod.timestamp(str(mod_time)) if mod_time else None
                mod_ts = parsed_mod.timestamp() if parsed_mod else 0.0
                db_states[sid] = {
                    "cid": cid,
                    "project": collector_mod.workspace_project_name(uris) or meta_map.get(cid, {}).get("project") or "Gemini",
                    "status": status or "",
                    "modTs": mod_ts
                }
        except (OSError, sqlite3.Error, ValueError):
            pass
        finally:
            if conn is not None:
                conn.close()

    # 补充扫描最近活跃的 brain 转录目录, 防止数据库短暂写锁期间任务闪断消失
    brain_dir = gemini_home / "brain"
    if brain_dir.is_dir() and not brain_dir.is_symlink():
        try:
            recent_brains = []
            for entry in os.scandir(brain_dir):
                if not entry.is_dir(follow_symlinks=False):
                    continue
                cid = entry.name
                if meta_map.get(cid, {}).get("subagent"):
                    continue
                tp = pathlib.Path(entry.path) / ".system_generated/logs/transcript.jsonl"
                try:
                    tm = tp.stat().st_mtime
                    if now_ts - tm < 900:
                        recent_brains.append((tm, cid))
                except OSError:
                    continue
            for _, cid in sorted(recent_brains, reverse=True)[:12]:
                sid = collector_mod.digest("gemini-session", cid)
                if sid not in db_states:
                    db_states[sid] = {
                        "cid": cid,
                        "project": meta_map.get(cid, {}).get("project") or "Gemini",
                        "status": "",
                        "modTs": 0.0
                    }
        except OSError:
            pass

    tails = {}
    for sid, info in db_states.items():
        tail = read_gemini_transcript_tail(gemini_home, info["cid"], collector_mod)
        if tail:
            tails[sid] = tail
        is_db_running = info["status"] == "CASCADE_RUN_STATUS_RUNNING"
        latest_act = max(info["modTs"], tail["mtime"] if tail else 0.0)
        is_tail_inflight = bool(
            tail and tail["inFlight"] and (now_ts - tail["mtime"] < 600)
            and not (info["status"] == "CASCADE_RUN_STATUS_IDLE" and info["modTs"] > tail["mtime"] + 2)
        )
        if (is_db_running and now_ts - latest_act < 14400) or is_tail_inflight:
            existing = tasks_by_id.get(sid, {})
            # 数据库的运行标记可能覆盖整个审批期, 仅有额度的状态栏刷新也可能写成 completed
            if existing.get("state") in ("waiting", "ended") and float(existing["updatedAt"]) + 2 >= latest_act:
                continue
            start_ts = existing.get("startedAt") or (tail["startedAt"] if tail else None) or info["modTs"] or (now_ts - 5)
            prev_changed = existing.get("stateChangedAt") if existing.get("state") == "running" else start_ts
            merged = dict(existing)
            if existing.get("state") != "running":
                for key in ("hasBlockingInputRequest", "stage", "eventName"):
                    merged.pop(key, None)
            merged.update({
                "id": sid,
                "provider": "gemini",
                "state": "running",
                "project": existing.get("project") if existing.get("project") not in (None, "", "未知", "Gemini") else info["project"],
                "startedAt": start_ts,
                "updatedAt": now_ts,
                "lastProgressAt": min(now_ts, max(latest_act, prev_changed or start_ts)),
                "stateChangedAt": prev_changed or start_ts,
                "stage": existing.get("stage") or "thinking",
                "eventName": existing.get("eventName") or "UserPromptSubmit"
            })
            tasks_by_id[sid] = merged
        elif (observed is not None and sid in observed and sid not in tasks_by_id
              and info["status"] == "CASCADE_RUN_STATUS_IDLE" and observed[sid] <= info["modTs"] <= now_ts):
            # 没有状态栏时也要确认本机见过的运行任务已结束, 目录消失不算完成
            tasks_by_id[sid] = dict(state="completed", startedAt=observed[sid], updatedAt=info["modTs"])

    result = []
    for sid, item in tasks_by_id.items():
        state = item.get("state", "unknown")
        updated = float(item.get("updatedAt", now_ts))
        started = float(item.get("startedAt", max(1.0, updated - 1)))
        db_info = db_states.get(sid)
        tail = tails.get(sid)
        if tail is None and db_info:
            tail = read_gemini_transcript_tail(gemini_home, db_info["cid"], collector_mod)
        if state in ("running", "waiting"):
            if db_info and db_info["status"] == "CASCADE_RUN_STATUS_IDLE" and db_info["modTs"] > updated + 2:
                state = "completed"
                updated = db_info["modTs"]
            elif now_ts - updated > 600:
                # 断联或进程异常退出时只标记为待确认, 不伪造终止
                state = "unknown"
        elif state in ("completed", "ended") and now_ts - updated > 900:
            continue
        if state == "ended" and updated <= started:
            updated = started + 0.5
        proj_val = item.get("project")
        if not proj_val or proj_val in ("未知", "Gemini"):
            proj_val = (db_info["project"] if db_info else None) or proj_val or "Gemini"
        model_val = item.get("modelName") or (tail["modelName"] if tail else None) or default_model
        effort_val = item.get("effort") or (tail["effort"] if tail else None) or parse_gemini_effort(model_val)
        token_val = item.get("tokenUsage") if isinstance(item.get("tokenUsage"), dict) else (tail["tokenUsage"] if tail else None)
        row = {
            "id": sid,
            "provider": "gemini",
            "state": state,
            "project": collector_mod.text(proj_val, 100),
            "startedAt": min(started, updated),
            "updatedAt": max(started, updated),
            "stateChangedAt": float(item.get("stateChangedAt", min(started, updated)))
        }
        if state == "running":
            row["lastProgressAt"] = item.get("lastProgressAt") or row["stateChangedAt"]
        if isinstance(model_val, str) and model_val:
            row["modelName"] = collector_mod.text(model_val, 100)
        if isinstance(effort_val, str) and effort_val:
            row["effort"] = collector_mod.text(effort_val, 40)
        for optional_key in ("stage", "eventName"):
            val = item.get(optional_key)
            if isinstance(val, str) and val:
                row[optional_key] = collector_mod.text(val, 100)
        if isinstance(item.get("activeSubagentCount"), int) and 0 <= item["activeSubagentCount"] <= 1000:
            row["activeSubagentCount"] = item["activeSubagentCount"]
        if isinstance(item.get("pendingInputCount"), int) and 0 <= item["pendingInputCount"] <= 1000:
            row["pendingInputCount"] = item["pendingInputCount"]
        if isinstance(item.get("hasBlockingInputRequest"), bool):
            row["hasBlockingInputRequest"] = item["hasBlockingInputRequest"]
        if isinstance(token_val, dict):
            row["tokenUsage"] = token_val
        result.append(row)
    if observed is not None:
        starts = {row["id"]: row["startedAt"] for row in result[:120]
                  if row["state"] in ("running", "waiting") or (row["state"] == "completed" and row["id"] in observed)}
        observed.clear()
        observed.update(starts)
    return result[:120]


def wire_windows(windows, preserve_resets=False):
    windows = windows[-128:]
    if len(json.dumps(windows, separators=(",", ":"))) <= 48 * 1024:
        return windows
    result = []
    for win in windows:
        points = win["observations"]
        if len(points) > 3 and preserve_resets and win["decreased"]:
            peak = max(range(len(points)), key=lambda i: points[i]["used"])
            keep = {0, peak, len(points) - 1}
            # 保留每段峰值和归零前后回执, 同一天再次归零也能按原时间拆分
            segment_peak = 0
            for i in range(1, len(points)):
                used, previous = points[i]["used"], points[i - 1]["used"]
                if used < previous or (previous == 0 and used > 0):
                    keep.update((i - 1, i, segment_peak))
                if used == 0 or used > points[segment_peak]["used"]:
                    segment_peak = i
            keep.add(segment_peak)
            points = [points[i] for i in sorted(keep)]
        elif len(points) > 3:
            points = [points[0], max(points, key=lambda p: p["used"]), points[-1]]
        result.append(dict(win, observations=points))
    if preserve_resets:
        size = len(json.dumps(result, separators=(",", ":")))
        for win in sorted(result, key=lambda item: len(item["observations"]), reverse=True):
            if size <= 48 * 1024 or len(win["observations"]) <= 3:
                break
            # 仅将超出预算的长曲线退回旧摘要, 保留其他周的清零证据
            points = win["observations"]
            short = [points[0], max(points, key=lambda point: point["used"]), points[-1]]
            size -= len(json.dumps(points, separators=(",", ":"))) - len(json.dumps(short, separators=(",", ":")))
            win["observations"] = short
    return result


class LiveTaskReader:
    def __init__(self, collector, homes, additional_dirs, usage_dir):
        self.collector = collector
        self.homes = homes
        self.usage_dir = usage_dir
        extra = collector.additional_home_paths(homes, additional_dirs)
        self.roots = directory_roots(homes, extra)
        self.api_homes = {path for path, api_only in extra["codex"] if api_only}
        self.codex_sessions = {}
        self.codex_event_batches = {}
        self.claude_clocks = {}
        self.gemini_starts = {}
        self.multiple_worker_homes = bool(extra["codex"] or extra["claude"])
        self.next_worker_scan = 0
        self.worker_files = ()

    def close(self):
        for session in self.codex_sessions.values():
            session.close()
        self.codex_sessions.clear()
        self.persist_codex_events()

    def persist_codex_events(self):
        if not any(self.codex_event_batches.values()):
            return
        try:
            db = self.collector.Database(self.usage_dir)
        except (OSError, ValueError, sqlite3.Error):
            return
        try:
            for home, events in self.codex_event_batches.items():
                if not events:
                    continue
                try:
                    with db.connection:
                        db.connection.execute("BEGIN IMMEDIATE")
                        api_home = home in self.api_homes
                        eligible = home == self.homes["codex"]
                        home_key = self.collector.digest("usage-home", "codex", str(home.resolve()))
                        for record in events.values():
                            scoped = dict(record, auth="api" if api_home else "unknown", subscriptionEligible=eligible)
                            db.put(scoped, fallback_auth=api_home, home_key=home_key)
                except (OSError, ValueError, sqlite3.Error):
                    continue
                events.clear()
        finally:
            db.connection.close()

    def read(self, enabled, now=None, *, include_primary_codex=True):
        # Windows 仅采集用量日志, 无法通过 Unix 套接字确认已加载的会话
        if sys.platform == "win32":
            return []
        now = time.time() if now is None else now
        tasks = []
        if "codex" in enabled:
            codex_homes = self.roots["codex"] if include_primary_codex else self.roots["codex"][1:]
            claude_home = self.homes["claude"] if "claude" in enabled else None
            for home in codex_homes:
                if home not in self.codex_sessions:
                    session = CodexProbeSession(self.codex_event_batches.setdefault(home, {}))
                    if self.multiple_worker_homes:
                        session.exec_tracker.lookup = self.owned_exec_rollouts
                    self.codex_sessions[home] = session
                tasks.extend(self.codex_sessions[home].read(home, self.collector, now, claude_home))
        elif self.codex_sessions:
            self.close()
        self.persist_codex_events()
        for provider in ("claude", "gemini"):
            if provider not in enabled:
                continue
            for home in self.roots[provider]:
                try:
                    if provider == "claude":
                        clocks = self.claude_clocks.setdefault(str(home), {})
                        tasks.extend(read_claude_live_tasks(home, self.collector, now, clocks))
                    else:
                        observed = None if include_primary_codex else self.gemini_starts.setdefault(home, {})
                        tasks.extend(read_gemini_live_tasks(home, self.collector, now, observed))
                except (OSError, ValueError, TypeError, sqlite3.Error):
                    continue
        unique = {}
        for task in tasks:
            if include_primary_codex and task["provider"] != "codex":
                # Claude 和 agy 的进展时间仅供本机防睡眠使用
                task.pop("lastProgressAt", None)
            if task["state"] in ("completed", "ended") and now - task["updatedAt"] >= 600:
                continue
            # 日志副本和重复订阅沿用同一任务 ID, 优先采用可确认的最新状态
            previous = unique.get(task["id"])
            if previous is None or (task["state"] != "unknown", task["updatedAt"]) > (
                    previous["state"] != "unknown", previous["updatedAt"]):
                unique[task["id"]] = task
        ordered = sorted(unique.values(), key=lambda t: (t["state"] in ("running", "waiting"), t["updatedAt"]), reverse=True)
        result, size = [], 0
        for task in ordered[:200]:
            size += len(self.collector.encode(task).encode()) + 1
            if size > 128 * 1024:
                break
            result.append(task)
        return result

    def owned_exec_rollouts(self, codex_home, _):
        clock = time.monotonic()
        if clock >= self.next_worker_scan:
            files = set()
            for name in claude_exec_files(self.roots["claude"]):
                if name.endswith(".jsonl"):
                    files.add(name)
                    if len(files) >= 128 * len(self.roots["codex"]):
                        break
            self.worker_files = tuple(sorted(files))
            self.next_worker_scan = clock + 5
        return owned_exec_rollouts(codex_home, None, names=self.worker_files)

    def read_local_snapshot(self, enabled):
        now = time.time()
        gemini = read_live_state(self.homes["gemini"]) if "gemini" in enabled else {}
        quotas = merge_quotas_with_live([], self.homes, enabled, self.collector, now, gemini)
        return {"tasks": self.read(enabled, now, include_primary_codex=False), "quotas": quotas,
                "geminiAccountKey": gemini.get("activeAccount"),
                "claudeQuotaSync": "claude" in enabled and self.collector.native_claude_cache(
                    self.homes["claude"]).get("codexbar_sync") is True}


class ProbeAgent:
    def __init__(self, config_path=None, state_dir=None):
        self.collector_mod = load_collector_module()
        self.config_path = config_path or (config_directory() / "config.json")
        self.state_dir = state_dir or probe_state_directory()
        self.state_dir.mkdir(parents=True, exist_ok=True, mode=0o700)
        with self.config_path.with_suffix(".install.lock").open("a") as lock:
            self.collector_mod.lock_file(lock, shared=True, blocking=True)
            self.config = self._load_config()
            self.homes = primary_homes(self.config)
            self.additional_dirs = read_additional_dirs(self.config_path, self.homes, self.collector_mod)
            self.directory_stamp = directory_config_stamp(self.config_path)
        self.live = LiveTaskReader(self.collector_mod, self.homes, self.additional_dirs, self.state_dir / "usage")
        self.last_scan_mono = 0.0
        self.last_push_mono = 0.0
        self.history_thread = None
        self.last_live_fingerprint = ""
        self.was_active = False
        self.gemini_account = None
        self.gemini_scope = None

    def _load_config(self, data=None):
        if data is None:
            data = json.loads(self.config_path.read_bytes())
        if not isinstance(data, dict):
            raise ValueError("探针配置格式无效")
        hub = str(data.get("hubURL") or "").rstrip("/")
        node_id = str(data.get("nodeID") or "").strip()
        signing_key = str(data.get("signingKey") or "").strip()
        if not hub or not re.fullmatch(r"[A-Za-z0-9_.-]{1,80}", node_id) or not re.fullmatch(r"[0-9a-f]{64}", signing_key):
            raise ValueError("探针配置缺少有效的中枢地址, 节点标识或签名密钥")
        providers = data.get("enabledProviders")
        if not isinstance(providers, list):
            providers = list(VALID_PROVIDERS)
        providers = [p for p in providers if p in VALID_PROVIDERS]
        return {
            "hubURL": hub,
            "nodeID": node_id,
            "signingKey": signing_key,
            "enabledProviders": providers,
            "bridgeStatusLine": sys.platform != "win32" and bool(data.get("bridgeStatusLine", True)),
            "codexHome": data.get("codexHome", ""),
            "claudeHome": data.get("claudeHome", ""),
            "geminiHome": data.get("geminiHome", "")
        }

    def _save_config_updates(self, enabled_providers, bridge_statusline):
        valid = [p for p in enabled_providers if p in VALID_PROVIDERS]
        bridge = bridge_statusline if isinstance(bridge_statusline, bool) else self.config["bridgeStatusLine"]
        if sys.platform == "win32":
            bridge = False
        old = self.config["enabledProviders"]
        if valid == old and bridge == self.config["bridgeStatusLine"]:
            return
        with self.config_path.with_suffix(".install.lock").open("a") as lock:
            try:
                # 安装器持锁时可能正在等待本进程退出, 下一次心跳再接收中枢设置
                self.collector_mod.lock_file(lock)
            except BlockingIOError:
                return
            current = json.loads(self.config_path.read_bytes())
            normalized = self._load_config(current)
            keys = ("nodeID", "hubURL", "signingKey", "codexHome", "claudeHome", "geminiHome")
            if any(normalized[k] != self.config[k] for k in keys):
                return
            if directory_config_stamp(self.config_path) != self.directory_stamp:
                return
            if set(valid) - set(old):
                sync = self.read_sync_cursor()
                sync["cursor"] = 0
                self.write_sync_cursor(sync)
            if valid != old:
                if "codex" not in valid:
                    self.live.close()
                self.last_scan_mono = 0
            current.update(enabledProviders=valid, bridgeStatusLine=bridge)
            self.collector_mod.atomic_write(self.config_path, (json.dumps(current, indent=2) + "\n").encode())
            self.config.update(enabledProviders=valid, bridgeStatusLine=bridge)
            self.reconcile_bridges()

    def detected_providers(self):
        return detect_installed_providers(self.live.roots)

    def reconcile_bridges(self):
        try:
            reconcile_directory_bridges(self.collector_mod, self.homes, self.additional_dirs,
                                       self.config["enabledProviders"], self.config["bridgeStatusLine"])
        except self.collector_mod.BridgeConfigurationError as error:
            print("CodexBarProbe: " + str(error), file=sys.stderr)

    def run_usage_scan(self):
        enabled = self.config["enabledProviders"]
        if not enabled:
            return
        db = self.collector_mod.Database(self.state_dir / "usage")
        try:
            collector = self.collector_mod.Collector(
                db, self.homes["codex"], self.homes["claude"], enabled, budget=15, gemini_home=self.homes["gemini"],
                additional_dirs=self.additional_dirs
            )
            collector.collect()
        finally:
            db.connection.close()
        if "gemini" in enabled:
            try:
                ledger = self.collector_mod.GeminiValuationLedger(self.state_dir / "usage", self.homes["gemini"], budget=6)
                try:
                    ledger.scan(usage_collected=True)
                    self.gemini_scope = ledger.export(include_records=False)
                    self.gemini_account = self.gemini_scope.get("accountKey")
                finally:
                    ledger.connection.close()
            except (OSError, ValueError, sqlite3.Error):
                pass

    def read_sync_cursor(self):
        cursor_file = self.state_dir / "push_cursor.json"
        if cursor_file.is_file():
            try:
                return json.loads(cursor_file.read_text())
            except (OSError, ValueError):
                pass
        return {"epoch": "", "cursor": 0, "valuationAt": 0.0}

    def write_sync_cursor(self, state):
        self.collector_mod.atomic_write(self.state_dir / "push_cursor.json", self.collector_mod.encode(state).encode())

    def update_claude_display(self, synced):
        directory = self.homes["claude"] / "codexbar-usage"
        path = directory / "claude-quota.json"
        if directory.is_symlink() or path.is_symlink():
            return
        try:
            snapshot = self.collector_mod.clean_claude_snapshot(synced, time.time())
            if not snapshot:
                path.unlink(missing_ok=True)
                return
            data = self.collector_mod.encode(snapshot).encode()
            if path.is_file() and path.stat().st_size == len(data) and path.read_bytes() == data:
                return
            directory.mkdir(mode=0o700, exist_ok=True)
            self.collector_mod.atomic_write(path, data)
        except OSError:
            pass

    def send_push(self, body):
        def send_signed_push(bypass_proxy):
            ts_val = str(int(time.time()))
            nonce_val = secrets.token_hex(16)
            sig_val = sign_request(self.config["signingKey"], self.config["nodeID"], ts_val, nonce_val, body)
            request_obj = urllib.request.Request(
                self.config["hubURL"] + "/v1/push",
                data=body,
                method="POST",
                headers={
                    "Content-Type": "application/json",
                    "Accept": "application/json",
                    "User-Agent": f"CodexBarProbe/{PROBE_VERSION}",
                    "X-CodexBar-Node": self.config["nodeID"],
                    "X-CodexBar-Timestamp": ts_val,
                    "X-CodexBar-Nonce": nonce_val,
                    "X-CodexBar-Signature": sig_val
                }
            )
            chain = [urllib.request.ProxyHandler({})] if bypass_proxy else []
            if ctx is not None:
                chain.append(urllib.request.HTTPSHandler(context=ctx))
            with urllib.request.build_opener(*chain).open(request_obj, timeout=15) as resp_obj:
                return json.loads(resp_obj.read(65536))

        ctx = ssl.create_default_context() if self.config["hubURL"].startswith("https://") else None
        host = (urllib.parse.urlsplit(self.config["hubURL"]).hostname or "").lower()
        is_local_net = (
            host in ("localhost", "127.0.0.1", "::1")
            or host.endswith(".local")
            or host.startswith("192.168.")
            or host.startswith("10.")
            or host.startswith("100.")
            or bool(re.match(r"^172\.(1[6-9]|2[0-9]|3[0-1])\.", host))
        )
        try:
            return send_signed_push(bypass_proxy=True)
        except urllib.error.HTTPError:
            raise
        except urllib.error.URLError:
            if is_local_net:
                raise
            return send_signed_push(bypass_proxy=False)

    def start_codex_history(self, request):
        if not isinstance(request, str) or not re.fullmatch("[0-9a-f]{32}", request):
            return
        if self.history_thread and self.history_thread.is_alive():
            return
        # 与实时心跳分开, 大目录首次回填时仍可及时上报任务
        self.history_thread = threading.Thread(target=self.push_codex_history, args=(request,), daemon=True)
        self.history_thread.start()

    def push_codex_history(self, request):
        collector = self.collector_mod
        home = self.homes["codex"]
        account = collector.codex_account_key(home)

        def send(**fields):
            part = {"request": request, "accountKey": account, **fields}
            return self.send_push(collector.encode({"protocol": 2, "codexHistoryPart": part}).encode())

        try:
            if not account:
                send(error="unavailable")
                return
            reply = send(begin=True)
            if reply.get("ok") is not True:
                return
            known = set(reply.get("known", []))
            directory = collector.default_source_state_dir(home, self.homes["claude"], self.homes["gemini"])
            exports = []
            for ledger_type in (collector.SourceQuotaHistory, collector.TokenValueHistory):
                for _ in range(4):
                    if "codex" not in self.config["enabledProviders"] or collector.codex_account_key(home) != account:
                        send(error="unavailable")
                        return
                    ledger = ledger_type(directory, home, budget=10)
                    try:
                        ledger.scan()
                        if ledger.complete:
                            value = ledger.export(account)
                            if value.get("accountKey") != account:
                                send(error="unavailable")
                                return
                            exports.append(value)
                            break
                    finally:
                        ledger.connection.close()
                else:
                    send(error="incomplete")
                    return
            quota, tokens = exports
            # 固定从旧到新排列, 时间戳等变化字段放在末尾, 复用中枢已确认的块
            records = tokens.pop("records")
            records.reverse()
            raw = collector.encode({"tokens": {"records": records, **tokens}, "quota": quota}).encode()
            if len(raw) > 24 * 1024 * 1024:
                send(error="incomplete")
                return
            size = 256 * 1024
            order = []
            for offset in range(0, len(raw), size):
                block = raw[offset:offset + size]
                digest = hashlib.sha256(block).hexdigest()
                order.append(digest)
                if digest in known:
                    continue
                if "codex" not in self.config["enabledProviders"] or collector.codex_account_key(home) != account:
                    send(error="unavailable")
                    return
                reply = send(block=base64.b64encode(zlib.compress(block, 1)).decode("ascii"))
                if reply.get("ok") is not True:
                    return
            if collector.codex_account_key(home) != account:
                send(error="unavailable")
                return
            send(order=order)
        except (OSError, ValueError, TypeError, sqlite3.Error, urllib.error.URLError):
            try:
                send(error="incomplete")
            except (OSError, ValueError, urllib.error.URLError):
                pass

    def push_once(self, force_scan=False):
        now_mono = time.monotonic()
        live_tasks = self.live.read(self.config["enabledProviders"])
        currently_active = any(t.get("state") in ("running", "waiting") for t in live_tasks)
        just_finished = self.was_active and not currently_active
        self.was_active = currently_active
        did_scan = False
        if self.config["enabledProviders"] and (force_scan or just_finished or (now_mono - self.last_scan_mono >= 60) or self.last_scan_mono == 0.0):
            self.run_usage_scan()
            self.last_scan_mono = time.monotonic()
            did_scan = True

        enabled = self.config["enabledProviders"]
        usage_dir = self.state_dir / "usage"
        detected = self.detected_providers() if enabled else []
        codex_auth = "unknown"
        if "codex" in enabled and "codex" in detected and len(self.live.roots["codex"]) == 1:
            codex_auth = self.collector_mod.codex_authentication_type(self.homes["codex"])

        for page_idx in range(6):
            sync = self.read_sync_cursor()
            exported = {"epoch": "", "cursor": 0, "reset": False, "hasMore": False, "records": [], "quotas": [], "warnings": []}
            if (usage_dir / "usage-v1.sqlite").is_file() and enabled:
                db = self.collector_mod.Database(usage_dir, writable=False)
                try:
                    limit = 400
                    while True:
                        exported = db.export(sync.get("epoch", ""), int(sync.get("cursor", 0)), limit, enabled)
                        if limit == 1 or len(self.collector_mod.encode(exported["records"]).encode()) <= 192 * 1024:
                            break
                        limit //= 2
                finally:
                    db.connection.close()

            now_ts = time.time()
            gemini_state = read_live_state(self.homes["gemini"]) if "gemini" in enabled else {}
            merged_quotas = merge_quotas_with_live(exported.get("quotas", []), self.homes, enabled, self.collector_mod, now_ts, gemini_state)

            gemini_val = None
            if page_idx == 0 and did_scan and "gemini" in enabled and self.gemini_scope:
                gemini_val = {k: self.gemini_scope[k] for k in ("accountScoped", "accountKey", "planTier")}
                gemini_val["windows"] = wire_windows(self.gemini_scope["windows"])
            claude_val = None
            if page_idx == 0 and did_scan:
                if "claude" in enabled:
                    try:
                        c_export = self.collector_mod.scan_claude_weekly_windows(self.homes["claude"], budget=2, directory=usage_dir)
                        if c_export.get("windows"):
                            claude_val = {"windows": wire_windows(c_export["windows"], preserve_resets=True)}
                    except Exception:
                        pass

            live_fp = hashlib.sha256(self.collector_mod.encode({
                "tasks": [{k: v for k, v in t.items() if k != "updatedAt"} for t in live_tasks],
                "quotas": merged_quotas,
                "geminiAccountKey": gemini_state.get("activeAccount")
            }).encode()).hexdigest()
            has_records = bool(exported.get("records")) or bool(exported.get("reset"))
            if page_idx == 0 and not did_scan and not force_scan and not has_records and live_fp == self.last_live_fingerprint and (now_mono - self.last_push_mono < 30):
                return True

            clean_warnings = [w for w in exported.get("warnings", []) if w != "首次或增量扫描尚未完成, 下次刷新继续"]
            payload = {
                "protocol": 2,
                "sentAt": now_ts,
                "probeVersion": PROBE_VERSION,
                "platform": f"{platform.system()} {platform.machine()}",
                "detectedProviders": detected,
                "epoch": exported.get("epoch", ""),
                "reset": bool(exported.get("reset", False)),
                "records": exported.get("records", []),
                "quotas": merged_quotas,
                "warnings": clean_warnings,
                "geminiPlan": exported.get("geminiPlan") or (gemini_val or {}).get("planTier"),
                "currentCodexAuthentication": codex_auth,
                "liveTasks": live_tasks,
                "geminiValuation": gemini_val,
                "claudeValuation": claude_val
            }
            if "gemini" in enabled:
                payload["geminiAccountKey"] = gemini_state.get("activeAccount") or self.gemini_account
                if gemini_val and gemini_val.get("accountKey") != payload["geminiAccountKey"]:
                    payload["geminiValuation"] = None
                if payload["geminiAccountKey"] != self.gemini_account:
                    payload["geminiPlan"] = None
            if "claude" in enabled:
                cache = self.collector_mod.native_claude_cache(self.homes["claude"])
                if cache.get("codexbar_sync") is True:
                    payload["claudeQuotaSync"] = self.collector_mod.clean_claude_snapshot(cache.get("quota"), now_ts)
            body = self.collector_mod.encode(payload).encode()

            reply = self.send_push(body)
            self.last_push_mono = time.monotonic()
            self.last_live_fingerprint = live_fp
            if not isinstance(reply, dict) or reply.get("ok") is not True or not isinstance(reply.get("desiredProviders"), list):
                raise ValueError("中枢未确认本次同步")
            desired = reply["desiredProviders"]
            if "codex" in enabled and "codex" in desired:
                self.start_codex_history(reply.get("codexHistoryRequest"))
            if "claude" in enabled:
                # 仅供状态栏显示, 不允许把中枢读数作为本机采集结果发回
                synced = reply.get("claudeQuotaSync") if "claude" in desired and "claudeQuotaSync" in payload else None
                self.update_claude_display(synced)
            if enabled and set(desired) == set(enabled):
                self.write_sync_cursor({"epoch": exported["epoch"], "cursor": exported["cursor"]})
            self._save_config_updates(desired, reply.get("bridgeStatusLine"))
            if set(desired) != set(enabled):
                break
            if not exported.get("hasMore"):
                break
        return True

    def serve_forever(self):
        self.reconcile_bridges()
        stopped = threading.Event()

        def handle_stop(signum, frame):
            stopped.set()

        signal.signal(signal.SIGTERM, handle_stop)
        signal.signal(signal.SIGINT, handle_stop)
        failures = 0
        force_next = True
        while not stopped.is_set():
            try:
                self.push_once(force_scan=force_next)
                force_next = False
                failures = 0
                delay = 3.0
            except (OSError, urllib.error.URLError, ValueError, sqlite3.Error) as err:
                failures = min(failures + 1, 6)
                delay = min(60.0, 3.0 * (2 ** (failures - 1)))
                print(f"CodexBarProbe: 推送暂缓 ({type(err).__name__}), 本地缓存已保留", file=sys.stderr)
            stopped.wait(delay)


def windows_logon_task(arguments=None):
    env = os.environ.copy()
    env.pop("CODEXBAR_TOKEN", None)
    if arguments:
        pythonw = pathlib.Path(sys.executable).with_name("pythonw.exe")
        if not pythonw.is_file():
            raise ValueError("Windows 后台运行需要 pythonw.exe")
        env["CODEXBAR_PYTHONW"] = str(pythonw)
        env["CODEXBAR_PROBE_ARGS"] = subprocess.list2cmdline(["-I", "-X", "utf8", *arguments[1:]])
    # 只操作当前用户的任务, 路径经环境变量传递以免被 PowerShell 当作代码解析
    script = r"""
$ErrorActionPreference = 'Stop'
$user = [Security.Principal.WindowsIdentity]::GetCurrent()
$name = 'CodexBarProbe-' + $user.User.Value
$task = Get-ScheduledTask -TaskPath '\' -TaskName $name -ErrorAction SilentlyContinue
"""
    if arguments:
        script += r"""
$action = New-ScheduledTaskAction -Execute $env:CODEXBAR_PYTHONW -Argument $env:CODEXBAR_PROBE_ARGS
$trigger = New-ScheduledTaskTrigger -AtLogOn -User $user.Name
$principal = New-ScheduledTaskPrincipal -UserId $user.Name -LogonType Interactive -RunLevel Limited
$settings = New-ScheduledTaskSettingsSet -ExecutionTimeLimit ([TimeSpan]::Zero) -MultipleInstances IgnoreNew -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -RestartCount 3 -RestartInterval (New-TimeSpan -Minutes 1)
Register-ScheduledTask -TaskName $name -Action $action -Trigger $trigger -Principal $principal -Settings $settings -Force | Out-Null
if ($task) { Stop-ScheduledTask -TaskName $name -TaskPath '\' }
Start-ScheduledTask -TaskName $name -TaskPath '\'
"""
    else:
        script += r"""
if ($task) {
    Stop-ScheduledTask -InputObject $task
    Unregister-ScheduledTask -InputObject $task -Confirm:$false
}
"""
    powershell = pathlib.Path(env["SYSTEMROOT"]) / "System32/WindowsPowerShell/v1.0/powershell.exe"
    subprocess.run([str(powershell), "-NoProfile", "-NonInteractive", "-Command", script],
                   env=env, stdin=subprocess.DEVNULL, timeout=30, check=True)


def install_service_files(probe_script_path, config_path, state_dir=None):
    arguments = [sys.executable, str(probe_script_path.resolve()), "run", "--config", str(config_path.resolve())]
    if state_dir is not None:
        arguments.extend(("--state-dir", str(state_dir.resolve())))
    if sys.platform == "win32":
        windows_logon_task(arguments)
        return "windows:CodexBarProbe"
    if sys.platform == "darwin":
        agents_dir = pathlib.Path.home() / "Library/LaunchAgents"
        agents_dir.mkdir(parents=True, exist_ok=True)
        label = "io.github.yatotm.codexbar.probe"
        plist_path = agents_dir / f"{label}.plist"
        plist_data = {
            "Label": label,
            "ProgramArguments": arguments,
            "RunAtLoad": True,
            "KeepAlive": True,
            "ProcessType": "Background",
            "StandardErrorPath": str((state_dir or probe_state_directory()).resolve() / "probe.err.log"),
            "StandardOutPath": "/dev/null"
        }
        plist_path.write_bytes(plistlib.dumps(plist_data))
        uid = str(os.getuid())
        subprocess.run(["/bin/launchctl", "bootout", f"gui/{uid}", str(plist_path)], capture_output=True)
        subprocess.run(["/bin/launchctl", "bootstrap", f"gui/{uid}", str(plist_path)], check=True, capture_output=True)
        return f"launchd:{label}"

    if shutil.which("systemctl"):
        systemctl = "/usr/bin/systemctl" if pathlib.Path("/usr/bin/systemctl").exists() else "/bin/systemctl"
        unit_body = "\n".join([
            "[Unit]",
            "Description=CodexBar Universal Telemetry Probe",
            "After=network-online.target",
            "",
            "[Service]",
            "Type=simple",
            "ExecStart=" + shlex.join(arguments).replace("%", "%%").replace("$", "$$"),
            "Restart=always",
            "RestartSec=5",
            "Nice=10",
            "UMask=0077",
            "NoNewPrivileges=yes",
            "",
            "[Install]",
            "WantedBy=default.target",
            ""
        ])
        if os.geteuid() == 0:
            unit_path = pathlib.Path("/etc/systemd/system/codexbar-probe.service")
            unit_body = unit_body.replace("WantedBy=default.target", "WantedBy=multi-user.target")
            unit_path.write_text(unit_body)
            subprocess.run([systemctl, "daemon-reload"], check=True, capture_output=True)
            subprocess.run([systemctl, "enable", "codexbar-probe.service"], check=True, capture_output=True)
            subprocess.run([systemctl, "restart", "codexbar-probe.service"], check=True, capture_output=True)
            return "systemd:system:codexbar-probe.service"
        user_units = pathlib.Path.home() / ".config/systemd/user"
        user_units.mkdir(parents=True, exist_ok=True)
        unit_path = user_units / "codexbar-probe.service"
        unit_path.write_text(unit_body)
        res = subprocess.run([systemctl, "--user", "daemon-reload"], capture_output=True)
        if res.returncode == 0:
            subprocess.run([systemctl, "--user", "enable", "codexbar-probe.service"], check=True, capture_output=True)
            subprocess.run([systemctl, "--user", "restart", "codexbar-probe.service"], check=True, capture_output=True)
            return "systemd:user:codexbar-probe.service"
    return "manual"


def uninstall_service_files():
    if sys.platform == "win32":
        windows_logon_task()
        return
    if sys.platform == "darwin":
        label = "io.github.yatotm.codexbar.probe"
        plist_path = pathlib.Path.home() / f"Library/LaunchAgents/{label}.plist"
        subprocess.run(["/bin/launchctl", "bootout", f"gui/{os.getuid()}", str(plist_path)], capture_output=True)
        plist_path.unlink(missing_ok=True)
        return
    systemctl = "/usr/bin/systemctl" if pathlib.Path("/usr/bin/systemctl").exists() else "/bin/systemctl"
    if pathlib.Path(systemctl).exists():
        if os.geteuid() == 0:
            subprocess.run([systemctl, "disable", "--now", "codexbar-probe.service"], capture_output=True)
            pathlib.Path("/etc/systemd/system/codexbar-probe.service").unlink(missing_ok=True)
            subprocess.run([systemctl, "daemon-reload"], capture_output=True)
        else:
            subprocess.run([systemctl, "--user", "disable", "--now", "codexbar-probe.service"], capture_output=True)
            (pathlib.Path.home() / ".config/systemd/user/codexbar-probe.service").unlink(missing_ok=True)
            subprocess.run([systemctl, "--user", "daemon-reload"], capture_output=True)


def install_probe(args):
    collector_mod = load_collector_module()
    if args.additional_dirs_base64 is not None:
        # Windows PowerShell 5 会改写传给原生程序的 JSON 引号
        args.additional_dirs = base64.b64decode(args.additional_dirs_base64, validate=True).decode("utf-8")
    raw_token = os.environ.get("CODEXBAR_TOKEN", "").strip()
    if args.token_stdin or (not raw_token and not sys.stdin.isatty()):
        raw_token = sys.stdin.readline().strip()
        if args.token_stdin and not raw_token:
            raise ValueError("未收到探针令牌")
    cfg_dir = args.config.parent if args.config else config_directory()
    cfg_path = args.config or (cfg_dir / "config.json")
    cfg_dir.mkdir(parents=True, exist_ok=True, mode=0o700)
    with cfg_path.with_suffix(".install.lock").open("a") as lock:
        collector_mod.lock_file(lock, blocking=True)
        install_probe_configuration(args, collector_mod, cfg_path, raw_token)


def install_probe_configuration(args, collector_mod, cfg_path, raw_token):
    existing = json.loads(cfg_path.read_bytes()) if cfg_path.is_file() else {}
    signing_key = derive_signing_key(raw_token) if raw_token else existing.get("signingKey", "")
    if not re.fullmatch(r"[0-9a-f]{64}", signing_key):
        raise ValueError("缺少有效的探针令牌 (请通过 CODEXBAR_TOKEN 环境变量传入)")
    hub = args.hub.rstrip("/")
    if not (hub.startswith("https://") or hub.startswith("http://")):
        raise ValueError("中枢地址必须以 https:// 或 http:// 开头")
    if not re.fullmatch(r"[A-Za-z0-9_.-]{1,80}", args.node):
        raise ValueError("探针节点标识无效")
    providers = existing.get("enabledProviders", list(VALID_PROVIDERS))
    if args.providers is not None:
        providers = collector_mod.parse_providers(args.providers) if args.providers else []
    config = {**existing,
        "hubURL": hub,
        "nodeID": args.node,
        "signingKey": signing_key,
        "enabledProviders": providers,
        "bridgeStatusLine": sys.platform != "win32" and not args.pure_readonly,
        "codexHome": args.codex_home or existing.get("codexHome", ""),
        "claudeHome": args.claude_home or existing.get("claudeHome", ""),
        "geminiHome": args.gemini_home or existing.get("geminiHome", "")
    }
    previous_homes = primary_homes(existing)
    previous_dirs = read_additional_dirs(cfg_path, previous_homes, collector_mod)
    homes = primary_homes(config)
    entries = previous_dirs if args.additional_dirs is None else collector_mod.parse_additional_dirs(args.additional_dirs)
    extra_homes = collector_mod.additional_home_paths(homes, entries)
    roots = directory_roots(homes, extra_homes)
    dirs_path = cfg_path.with_suffix(".dirs.json")
    legacy_path = cfg_path.with_suffix(".api-homes.json")
    explicit = args.additional_dirs is not None
    writes = {}
    if explicit or (previous_dirs and not dirs_path.exists()):
        compact = [e if e.get("isAPIOnly") else {"provider": e["provider"], "path": e["path"]} for e in entries]
        writes[dirs_path] = collector_mod.encode(compact).encode()
    if explicit:
        # 旧探针仅能读取明确标注为 API 的 Codex 目录, 清空时也要同步
        api_paths = list(dict.fromkeys(e["path"] for e in entries if e.get("isAPIOnly")))
        if api_paths or legacy_path.exists():
            writes[legacy_path] = collector_mod.encode(api_paths).encode()
    share_dir = probe_share_directory()
    share_dir.mkdir(parents=True, exist_ok=True, mode=0o700)
    installed_script = share_dir / "probe.py"
    if pathlib.Path(__file__).resolve() != installed_script.resolve():
        writes[installed_script] = pathlib.Path(__file__).read_bytes()
    writes[cfg_path] = (json.dumps(config, indent=2) + "\n").encode()
    state_dir = args.state_dir or probe_state_directory()
    state_dir.mkdir(parents=True, exist_ok=True, mode=0o700)
    original = {path: (path.read_bytes(), path.stat().st_mode & 0o777) if path.exists() else None for path in writes}
    written = []
    try:
        reconcile_directory_bridges(collector_mod, homes, entries, providers, config["bridgeStatusLine"],
                                   previous_homes, previous_dirs)
        for path, data in writes.items():
            mode = 0o700 if path == installed_script else 0o600
            if original[path] == (data, mode):
                continue
            collector_mod.atomic_write(path, data)
            written.append(path)
            os.chmod(path, mode)
    except Exception:
        for path in reversed(written):
            if original[path] is None:
                path.unlink(missing_ok=True)
            else:
                collector_mod.atomic_write(path, original[path][0])
                os.chmod(path, original[path][1])
        # 只恢复由安装器持有的桥接, 保留外部程序对同一配置的修改
        try:
            reconcile_directory_bridges(collector_mod, previous_homes, previous_dirs, existing.get("enabledProviders", []),
                                       existing.get("bridgeStatusLine", False), homes, entries)
        except collector_mod.BridgeConfigurationError:
            pass
        raise
    service_mode = "skipped" if args.no_service else install_service_files(installed_script, cfg_path, args.state_dir)
    print(collector_mod.encode({
        "ok": True,
        "nodeID": args.node,
        "hubURL": hub,
        "detectedProviders": detect_installed_providers(roots),
        "service": service_mode
    }))


def uninstall_probe(args):
    cfg_path = args.config or (config_directory() / "config.json")
    uninstall_service_files()
    if cfg_path.is_file():
        try:
            agent = ProbeAgent(config_path=cfg_path, state_dir=args.state_dir)
            agent.config["enabledProviders"] = []
            agent.reconcile_bridges()
        except Exception:
            pass
        cfg_path.unlink(missing_ok=True)
    print(json.dumps({"ok": True, "uninstalled": True}))


def local_directory_action(args):
    collector = load_collector_module()
    homes = primary_homes({p + "Home": getattr(args, p + "_home") for p in VALID_PROVIDERS})
    entries = collector.parse_additional_dirs(args.additional_dirs) if args.additional_dirs is not None else []
    enabled = collector.parse_providers(args.providers) if args.providers else []
    if args.command == "local-bridges":
        # 仅使用上次保存的目录定位旧桥接, 避免遍历用户主目录
        raw = sys.stdin.buffer.read(256 * 1024 + 1)
        if len(raw) > 256 * 1024:
            raise ValueError("目录配置过大")
        previous = json.loads(raw or b"{}")
        old_homes = primary_homes(previous) if previous else None
        old_dirs = collector.validate_additional_dirs(previous.get("additionalDirectories", []))
        reconcile_directory_bridges(collector, homes, entries, enabled, not args.pure_readonly, old_homes, old_dirs)
        return
    usage_dir = (args.state_dir.expanduser() if args.state_dir else
                 collector.default_source_state_dir(homes["codex"], homes["claude"], homes["gemini"]))
    reader = LiveTaskReader(collector, homes, entries, usage_dir)
    try:
        while True:
            request = sys.stdin.buffer.readline(32)
            if not request:
                return
            if request != b"snapshot\n":
                raise ValueError("无效的本机快照请求")
            print(collector.encode(reader.read_local_snapshot(enabled)), flush=True)
    finally:
        reader.close()


def build_arg_parser():
    p = argparse.ArgumentParser(description="CodexBar 通用单向探针客户端")
    p.add_argument("command", choices=("install", "uninstall", "run", "once", "status", "local-live", "local-bridges"))
    p.add_argument("--hub", default="")
    p.add_argument("--node", default="")
    p.add_argument("--token-stdin", action="store_true", help="从标准输入读取节点令牌")
    p.add_argument("--providers")
    p.add_argument("--pure-readonly", action="store_true", help="纯只读文件模式, 不包裹 statusLine")
    p.add_argument("--no-service", action="store_true", help="仅写入配置与桥接, 不注册后台服务")
    p.add_argument("--config", type=pathlib.Path)
    p.add_argument("--state-dir", type=pathlib.Path)
    p.add_argument("--codex-home", default="")
    p.add_argument("--claude-home", default="")
    p.add_argument("--gemini-home", default="")
    dirs = p.add_mutually_exclusive_group()
    dirs.add_argument("--additional-dirs", help="替换附加目录列表(JSON), 省略时沿用现有配置")
    dirs.add_argument("--additional-dirs-base64", help="使用 Base64 编码传递安装目录列表")
    return p


def main():
    os.umask(0o077)
    args = build_arg_parser().parse_args()
    if args.command in ("local-live", "local-bridges"):
        try:
            local_directory_action(args)
        except (OSError, ValueError, RuntimeError, sqlite3.Error) as error:
            message = str(error) if isinstance(error, ValueError) else "本机数据目录暂时不可用"
            print("CodexBar: " + message, file=sys.stderr)
            sys.exit(1)
        return
    if args.command == "install":
        install_probe(args)
        return
    if args.command == "uninstall":
        uninstall_probe(args)
        return
    agent = ProbeAgent(config_path=args.config, state_dir=args.state_dir)
    if args.command == "status":
        print(json.dumps({
            "probeVersion": PROBE_VERSION,
            "nodeID": agent.config["nodeID"],
            "hubURL": agent.config["hubURL"],
            "enabledProviders": agent.config["enabledProviders"],
            "detectedProviders": agent.detected_providers(),
            "bridgeStatusLine": agent.config["bridgeStatusLine"]
        }))
        return
    try:
        if args.command == "once":
            agent.reconcile_bridges()
            agent.push_once(force_scan=True)
            print(json.dumps({"ok": True}))
        else:
            agent.serve_forever()
    finally:
        agent.live.close()


if __name__ == "__main__":
    main()

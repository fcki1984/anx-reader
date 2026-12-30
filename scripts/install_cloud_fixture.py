"""Shared synthetic loopback server and read-only checks for clean install tests."""

from contextlib import contextmanager, closing
import hashlib
import json
import os
import secrets
import sqlite3
import subprocess
import time


def require(condition, message):
    if not condition:
        raise RuntimeError(message)


def wait(stage, predicate, timeout=45):
    deadline = time.monotonic() + timeout
    while time.monotonic() < deadline:
        result = predicate()
        if result:
            print("PASS", stage, flush=True)
            return result
        time.sleep(0.35)
    raise RuntimeError(f"Timeout waiting for {stage}")


def read_json(path):
    return json.loads(path.read_text(encoding="utf-8-sig"))


def rows(path, sql, args=()):
    with closing(sqlite3.connect(path.as_uri() + "?mode=ro", uri=True, timeout=3)) as db:
        return db.execute(sql, args).fetchall()


def scope_for(info):
    address = info["url"]
    require(address.startswith("http://127.0.0.1:") and address[17:].isdigit(),
            "Expected a loopback-only server")
    packed = json.dumps([address, info["libraryId"], info["generation"]], separators=(",", ":"))
    return hashlib.sha256(packed.encode()).hexdigest()


@contextmanager
def temporary_hub(work, install=None):
    # The server uses sqlite3.dll from this exact package on Windows.
    # Keep only explicit local static roots needed by the native WebView
    # integration. Never forward test credentials or arbitrary ANX settings.
    env = {k: v for k, v in os.environ.items() if not k.startswith("ANX_")}
    env.update({k: os.environ[k] for k in ("ANX_WEB_DIR", "ANX_FOLIATE_DIR") if k in os.environ})
    if install:
        env["PATH"] = str(install) + os.pathsep + env["PATH"]
    password = secrets.token_hex(16)
    with subprocess.Popen(["dart", "tool/windows_cloud_fixture.dart", str(work)],
                          cwd="server", env=env, stdin=subprocess.PIPE, text=True) as server:
        def command(value):
            server.stdin.write(value + "\n")
            server.stdin.flush()

        def ready():
            require(server.poll() is None, "Disposable Dart server exited")
            try:
                return read_json(work / "ready.json")
            except (FileNotFoundError, json.JSONDecodeError):
                return None

        try:
            command(password)
            info = wait("Dart loopback service", ready, 90)
            scope_for(info)
            yield info, password, command
            command("stop")
            require(server.wait(timeout=20) == 0, "Dart service did not close normally")
        finally:
            if server.poll() is None:
                server.kill()
                server.wait(timeout=10)


def trace(work):
    events = work / "events"
    lines = events.read_text().splitlines() if events.exists() else []
    require("forbidden" not in lines, "Unexpected model request")
    return lines


def progress_received(work, offset):
    # Accept both the browser's per-book patch and native sync reconciliation.
    return any(line in ("api/books/progress 200", "api/sync/progress 200", "api/sync/push 200")
               for line in trace(work)[offset:])


def browser_progress_received(work, offset):
    return "api/books/progress 200" in trace(work)[offset:]


def check_empty_hub(hub):
    for table in ("books", "notes", "blobs", "reading_time_counters"):
        require(not rows(hub, f"SELECT 1 FROM {table} LIMIT 1"), f"Unexpected data in {table}")

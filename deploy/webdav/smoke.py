"""Run only against a fresh loopback Compose project. Python 3.10+ and rclone."""

import argparse
import base64
import hashlib
import http.client
import os
from pathlib import Path
import secrets
import shutil
import socket
import subprocess
import tempfile
import time
import xml.etree.ElementTree as ET
from concurrent.futures import ThreadPoolExecutor
from threading import Barrier
from urllib.parse import quote, unquote


def run(folder, flutter):
    endpoint = os.environ.get("DOCKER_HOST") or subprocess.check_output(
        ["docker", "context", "inspect", "--format", "{{.Endpoints.docker.Host}}"], text=True
    ).strip()
    if not endpoint.startswith(("unix://", "npipe://")):
        raise SystemExit("Use a local Docker socket for this test")
    project = "anx-dav-" + secrets.token_hex(8)
    user, password = secrets.token_hex(8), secrets.token_hex(24)
    login = f"{user}:{password}".encode()
    auth = "Basic " + base64.b64encode(login).decode()
    for name in ("Dockerfile", ".dockerignore", "compose.yaml", "go.mod", "go.sum", "main.go"):
        shutil.copyfile(Path(__file__).with_name(name), folder / name)
    digest = folder / ".auth"
    digest.write_text(hashlib.sha256(login).hexdigest())
    digest.chmod(0o644)  # Readable by the unprivileged container UID.

    def compose(*args):
        return subprocess.check_output(
            ["docker", "compose", "-p", project, "-f", "compose.yaml", *args],
            cwd=folder, env=dict(os.environ, DAV_PORT="0"), text=True,
        ).strip()

    def request(method, name="", body=None, *, status, authorization=auth, **headers):
        conn = http.client.HTTPConnection(address, timeout=15)
        if authorization:
            headers["Authorization"] = authorization
        try:
            conn.request(method, "/dav/" + quote(name), body, headers)
            reply = conn.getresponse()
            data = reply.read()
            if reply.status not in status:
                raise AssertionError((method, name, reply.status, status))
            return reply.status, reply.headers, data
        finally:
            conn.close()

    def ready():
        nonlocal address
        address = compose("port", "webdav", "8080")
        host, port = address.split(":")
        assert host == "127.0.0.1" and 0 < int(port) < 65536
        for attempt in range(50):
            try:
                request("OPTIONS", status=[200])
                return
            except OSError:
                if attempt == 49:
                    raise
                time.sleep(0.1)

    def race(condition, success):
        start = Barrier(12, timeout=15)

        def upload(i):
            data = bytes([i]) * 65536
            start.wait()
            status, headers, _ = request("PUT", "race", data, status=[success, 412], **condition)
            return status, headers["ETag"], data

        with ThreadPoolExecutor(12) as pool:
            winner, = [result for result in pool.map(upload, range(12)) if result[0] == success]
        _, headers, data = request("GET", "race", status=[200])
        assert headers["ETag"] == winner[1] and data == winner[2]
        return winner[1]

    address = ""
    print(f"Testing temporary project {project}", flush=True)
    try:
        compose("up", "--build", "-d")
        ready()
        request("PROPFIND", authorization=None, status=[401])
        request("PUT", "denied", b"x", authorization="Basic eDp5", status=[401])
        request("GET", "denied", status=[404])
        request("MKCOL", "中文", status=[201])
        name = "中文/书 名#1.epub"
        create = {"If-None-Match": "*"}
        request("PUT", name, b"a", status=[412], **{"If-Match": "*"})
        _, headers, _ = request("PUT", name, b"a", status=[201], **create)
        request("PUT", name, b"b", status=[412], **create)
        for value in (b"b", b"c", b"d"):
            tag, date = headers["ETag"], headers["Date"]
            _, headers, _ = request("PUT", name, value, status=[204], **{"If-Match": tag})
            assert tag.startswith('"') and headers["ETag"] != tag
            request("PUT", name, b"x", status=[412], **{"If-Match": tag})
            if headers["Date"] == date:
                break
        else:
            raise AssertionError("no equal-length overwrite within the same second")
        current = headers["ETag"]
        assert request("HEAD", name, status=[200])[1]["ETag"] == current
        request("GET", name, status=[412], **{"If-Match": tag})
        _, _, xml = request("PROPFIND", "中文/", Depth="1", status=[207])
        props = {unquote(row.findtext("{DAV:}href")): row.findtext(".//{DAV:}getetag")
                 for row in ET.fromstring(xml)}
        assert props["/dav/" + name] == current
        _, headers, data = request("GET", name, status=[200])
        assert headers["ETag"] == current and data == value
        # A dropped connection must not truncate an already synced file.
        conn = http.client.HTTPConnection(address, timeout=10)
        try:
            conn.request("PUT", "/dav/" + quote(name), b"incomplete",
                         {"Authorization": auth, "If-Match": current, "Content-Length": "256"})
            conn.sock.shutdown(socket.SHUT_WR)
            assert conn.getresponse().status >= 400
        finally:
            conn.close()
        assert request("GET", name, status=[200])[2] == value
        dest = "中文/转移.epub"
        target = f"http://{address}/dav/{quote(dest)}"
        request("PUT", dest, b"old", status=[201])
        request("MOVE", name, Destination=target, Overwrite="F", status=[412])
        request("MOVE", name, Destination=target, Overwrite="T", status=[204])
        request("MOVE", name, Destination=target, Overwrite="T", status=[403, 404])
        request("GET", name, status=[404])
        for _ in range(3):
            previous = race(create, 201)
            assert race({"If-Match": previous}, 204) != previous
            request("DELETE", "race", status=[204])
        print("PASS auth, Chinese paths, MOVE retry, interrupted PUT, PROPFIND, ETags, 3 x 12 concurrent creates and updates")
        compose("restart", "webdav")
        ready()
        _, headers, data = request("GET", dest, status=[200])
        assert data == value and headers["ETag"] == current
        migrate(folder, address, user, password)
        compose("up", "-d", "--force-recreate")
        ready()
        assert request("GET", "anx/data/file/样例.epub", status=[200])[2] == b"book"
        print("PASS restart, complete anx/ copy, unchanged source, backup, container replacement")
        if flutter:
            # Start the app test without fixtures from the protocol checks.
            request("DELETE", "anx", status=[204])
            request("DELETE", "中文", status=[204])
            subprocess.run(
                ["flutter", "test", "--no-pub", "test/service/sync_v2_and_font_fix_test.dart",
                 "--plain-name", "216 isolated DAV", "-r", "expanded"],
                cwd=Path(__file__).resolve().parents[2],
                env=dict(os.environ, NO_PROXY="127.0.0.1", no_proxy="127.0.0.1",
                         ANX_TEST_DAV_URL=f"http://{address}/dav",
                         ANX_TEST_DAV_USER=user, ANX_TEST_DAV_PASSWORD=password),
                check=True,
            )
    finally:
        compose("down", "--volumes", "--rmi", "local")


def migrate(folder, address, user, password):
    source = folder / "anx"
    files = {"database7.db": b"legacy", "data/file/样例.epub": b"book", ".hidden": b"",
             "sync_v2/devices/phone/manifest.json": b"{}", "data/cover/封面.jpg": b"cover"}
    for path, data in files.items():
        dest = source / path
        dest.parent.mkdir(parents=True, exist_ok=True)
        dest.write_bytes(data)
    (source / "empty").mkdir()
    env = {k: v for k, v in os.environ.items() if not k.startswith("RCLONE_")}
    env.update(RCLONE_CONFIG=os.devnull, RCLONE_CONFIG_DAV_TYPE="webdav",
               RCLONE_CONFIG_DAV_VENDOR="other", RCLONE_CONFIG_DAV_USER=user,
               RCLONE_CONFIG_DAV_URL=f"http://{address}/dav/",
               NO_PROXY="127.0.0.1", no_proxy="127.0.0.1")

    def rclone(*args, stdin=None):
        return subprocess.check_output(["rclone", *args], env=env, input=stdin, text=True).strip()

    env["RCLONE_CONFIG_DAV_PASS"] = rclone("obscure", "-", stdin=password)
    rclone("copy", source, "dav:anx", "--create-empty-src-dirs")
    rclone("check", source, "dav:anx", "--download")
    backup = folder / "backup"
    rclone("copy", "dav:anx", backup, "--create-empty-src-dirs")
    for tree in (source, backup):
        assert (tree / "empty").is_dir()
        assert {str(p.relative_to(tree)): p.read_bytes() for p in tree.rglob("*") if p.is_file()} == files


if __name__ == "__main__":
    if not __debug__:
        raise SystemExit("Run Python without -O so assertions are active")
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--flutter", action="store_true", help="also test two isolated Sync v2 libraries")
    args = parser.parse_args()
    with tempfile.TemporaryDirectory(prefix="anx-webdav-") as work:
        run(Path(work), args.flutter)

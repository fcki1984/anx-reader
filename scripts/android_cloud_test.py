"""Clean signed APK on API 36. Start offline and then connect to a loopback library."""

from contextlib import closing, contextmanager
import os
from pathlib import Path
import re
import sqlite3
import subprocess
import tempfile
import time
import uuid
import xml.etree.ElementTree as ET
import zipfile

from android_install_test import PACKAGE, adb, import_comic, open_comic, require_offline, start, tap, wait_screen
from install_fixture import COLORS, png
from install_cloud_fixture import (
    check_empty_hub, progress_received, temporary_hub, trace, wait as wait_hub,
)

REPORT = Path("android-cloud-checks.txt")
REOPEN = "Library selection saved. Fully close and reopen the app to switch. Sync is paused for the current library."
LOCAL = "Use the local library on next launch"
CONNECT = "Connect to a cloud library"
PREVIEW = "Preview cloud library"
ACCEPT = "Open cloud library on next launch"
COMICS = "Sync comic files (CBZ)"


def report(message):
    print("Android signed cloud:", message, flush=True)
    with REPORT.open("a", encoding="utf-8") as log:
        print(message, file=log)


def require_ci():
    serial = os.environ.get("ANDROID_SERIAL", "")
    if (os.environ.get("GITHUB_ACTIONS") != "true" or
            os.environ.get("RUNNER_ENVIRONMENT") != "github-hosted" or
            not re.fullmatch(r"emulator-\d+", serial) or
            adb("get-serialno").decode().strip() != serial or
            adb("shell", "getprop", "ro.build.version.sdk").strip() != b"36"):
        raise RuntimeError("Requires the disposable GitHub-hosted API 36 emulator")


def labels(raw):
    result = {}
    fields = []
    for node in ET.fromstring(raw).iter("node"):
        if node.get("package") != PACKAGE:
            continue
        for key in ("content-desc", "text", "hint"):
            for line in node.get(key, "").splitlines():
                result[line.strip()] = node
        if node.get("class") == "android.widget.EditText":
            fields.append(node)
            if node.get("focused") == "true" and node.get("password") == "false":
                result["focused edit"] = node
            if node.get("password") == "true":
                result["password field"] = node
    # Some UIAutomator releases omit the hint attribute entirely. The dialog
    # has URL, device name and obscured password in that order.
    if len(fields) == 3 and fields[-1] is result.get("password field"):
        result["URL field"] = fields[0]
    return result


def screen():
    # Keep dialog contents out of the diagnostics, including during failures.
    remote = "/data/local/tmp/anx-cloud-" + uuid.uuid4().hex + ".xml"
    try:
        adb("shell", "uiautomator", "dump", remote)
        raw = adb("exec-out", "cat", remote)
        return labels(raw) if b"<hierarchy" in raw else {}
    except (subprocess.CalledProcessError, ET.ParseError):
        return {}
    finally:
        adb("shell", "rm", "-f", remote)


def wait(stage, *expected, scroll=False, focused=None):
    report("Checking " + stage)
    deadline = time.monotonic() + 60
    swipes = 0
    while time.monotonic() < deadline:
        time.sleep(1)
        nodes = screen()
        if all(label in nodes for label in expected) and (LOCAL not in expected or "Syncing" not in nodes) and (
            focused is None or nodes[focused].get("focused") == "true"
        ):
            return nodes
        if scroll and nodes and swipes < 3:
            width, height = map(int, re.findall(rb"(\d+)x(\d+)", adb("shell", "wm", "size"))[-1])
            adb("shell", "input", "swipe", str(width // 2), str(height * 3 // 4),
                str(width // 2), str(height * 2 // 5), "400")
            swipes += 1
    # Expected labels are constants or generated book titles, never field values.
    raise RuntimeError(f"{stage}: missing or unfocused {expected}, app labels={len(nodes)}")


def click(stage, label, *also, scroll=False):
    tap(wait(stage, label, *also, scroll=scroll)[label].get("bounds"))


def settings():
    click("settings tab", "Settings")
    click("sync settings", "Sync")


def login(url, password):
    settings()
    click("local library connection entry", CONNECT, "Using this device’s library")
    click("server URL", "URL field", "password field")
    # The keyboard can push the other fields out of the visible hierarchy.
    wait("URL focus", "focused edit", focused="focused edit")
    adb("shell", "input", "text", url)
    if b"mInputShown=true" in adb("shell", "dumpsys", "input_method"):
        adb("shell", "input", "keyevent", "KEYCODE_BACK")
    nodes = wait("verify exact loopback URL", "password field", "URL field", url)
    if nodes["URL field"].get("text") != url:
        raise RuntimeError("The Android address field does not contain the loopback URL")
    tap(nodes["password field"].get("bounds"))
    wait("password focus", "password field", focused="password field")
    # Never place the password in host process arguments or exception output.
    if not re.fullmatch(rb"[A-Za-z0-9_-]{32}", password):
        raise RuntimeError("Unexpected generated credential format")
    subprocess.run(["adb", "shell", "-T", "sh"], input=b"input text " + password + b"\n",
                   stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, timeout=30, check=True)
    if b"mInputShown=true" in adb("shell", "dumpsys", "input_method"):
        adb("shell", "input", "keyevent", "KEYCODE_BACK")
    click("submit preview", PREVIEW, "password field")
    click("confirm empty cloud without copying local books", ACCEPT, "Books 0 · 0.0 MB", PREVIEW)
    wait("saved cloud selection", REOPEN)


def stop():
    adb("shell", "am", "force-stop", PACKAGE)


def restart():
    stop()
    start()


def close_reader(title):
    for _ in range(2):
        adb("shell", "input", "keyevent", "KEYCODE_BACK")
        time.sleep(1)
    wait("return to shelf", title, "Import books")


def shelf(title, excluded):
    nodes = wait("isolated shelf", title, "Import books")
    if excluded in nodes:
        raise RuntimeError("Another library's book is visible")


def snapshot(data, title):
    path = data / "db/anx_cloud.db"
    with closing(sqlite3.connect(path.as_uri() + "?mode=ro", uri=True)) as db:
        books = db.execute("SELECT title, format, is_deleted, last_read_position, "
                           "reading_percentage FROM books").fetchall()
        devices = db.execute("SELECT platform FROM devices WHERE revoked_at_ms IS NULL").fetchall()
    if devices != [("android",)]:
        raise RuntimeError("Unexpected Android registration count")
    if title is None:
        check_empty_hub(path)
        return
    if len(books) != 1 or books[0][:3] != (title, "cbz", 0):
        raise RuntimeError("Cloud library changed or received a local book")
    return books[0][3:]


def make_comic(root):
    comic = root / ("cloud-" + uuid.uuid4().hex[:8] + ".cbz")
    with zipfile.ZipFile(comic, "x") as archive:
        for index, color in enumerate(reversed(COLORS)):
            archive.writestr(f"cloud-{index}.png", png(color))
    return comic


@contextmanager
def reverse(port):
    endpoint = f"tcp:{port}"
    adb("reverse", "--no-rebind", endpoint, endpoint)
    try:
        yield
    finally:
        adb("reverse", "--remove", endpoint)
        if any(row.split()[1:2] == [endpoint.encode()] for row in adb("reverse", "--list").splitlines()):
            raise RuntimeError("Cloud tunnel was not removed")


@contextmanager
def airplane():
    # Keep external networking off even during sign-in. Only an explicit adb
    # reverse mapping can connect the installed reader to this temporary hub.
    try:
        adb("shell", "cmd", "connectivity", "airplane-mode", "enable")
        adb("shell", "svc", "wifi", "disable")
        adb("shell", "svc", "data", "disable")
        time.sleep(3)
        require_offline()
        yield
    finally:
        adb("shell", "cmd", "connectivity", "airplane-mode", "disable")
        adb("shell", "svc", "wifi", "enable")
        adb("shell", "svc", "data", "enable")


def exercise(info, work, comic, password, command, local):
    port = int(info["url"].split(":")[-1])
    data = work / "hub"
    title = comic.stem
    with reverse(port):
        restart()
        shelf(local, title)
        login(info["url"], password.encode())
        snapshot(data, None)
        if trace(work).count("api/auth/login 200") != 2:
            raise RuntimeError("Expected preview and explicit Android sign-in")
        offset = len(trace(work))
        restart()
        nodes = wait("empty cloud shelf", "There are no books.", "Import books")
        if local in nodes or title in nodes:
            raise RuntimeError("A book was visible before the cloud import")
        wait_hub("empty library pulled after restart",
                 lambda: "api/sync/pull 200" in trace(work)[offset:], 90)
        settings()
        wait("cloud account", LOCAL, "Cloud connection enabled")
        snapshot(data, None)
        # New cloud accounts have comic file transfer disabled by default.
        click("enable comic download", COMICS, scroll=True)
        time.sleep(1)
        stop()
        snapshot(data, None)
        report("PASS first cloud pull left the server and reopened shelf empty")
        command(comic.name)
        wait_hub("server-only CBZ after empty-library proof", lambda: "seeded" in trace(work))
        if snapshot(data, title) != ("", 0):
            raise RuntimeError("The synthetic cloud book already has progress")
        start()
        shelf(title, local)
        open_comic("cloud-download", title, 1)
        close_reader(title)
        report("PASS preview, Android device login, restart and on-demand download")
        stop()  # close existing HTTP/SSE sockets before dropping the tunnel

    before = snapshot(data, title)
    if before[0] not in ("", "cbz:1:1:3:0"):
        raise RuntimeError("Unexpected cloud progress before offline reading")
    start()
    controls = open_comic("cloud-cached", title, 1)
    for page in (2, 3):
        tap(controls["Next Page"])
        controls = wait_screen(f"cloud-offline-{page}", f"Page {page} of 3")
    close_reader(title)
    restart()
    open_comic("cloud-offline-reopen", title, 3)
    close_reader(title)
    stop()
    require_offline()
    if snapshot(data, title) != before:
        raise RuntimeError("Offline change reached cloud before reconnection")
    report("PASS offline page 3 retained on restart, cloud still unchanged")

    offset = len(trace(work))
    with reverse(port):
        start()
        shelf(title, local)
        deadline = time.monotonic() + 90
        while snapshot(data, title) != ("cbz:1:3:3:0", 1.0):
            if time.monotonic() >= deadline:
                raise RuntimeError("Page 3 not committed after online restart")
            time.sleep(1)
        wait_hub("fresh authenticated progress receipt", lambda: progress_received(work, offset))
        report("PASS reconnected, exact cloud page 3 of 3")
        settings()
        click("switch back", LOCAL, "Cloud connection enabled")
        wait("saved local selection", REOPEN)
        restart()
        shelf(local, title)
        open_comic("cloud-return-local", local, 2)
        if snapshot(data, title) != ("cbz:1:3:3:0", 1.0):
            raise RuntimeError("Switching to local changed cloud progress")
        report("PASS original local comic still opens at page 2")


def main():
    require_ci()
    REPORT.write_text("", encoding="utf-8")
    with airplane(), tempfile.TemporaryDirectory(prefix="anx-api36-") as temp:
        # Keep the new app and library used for the empty shelf test. No older
        # executable, account, backup or copied application profile is needed.
        tap(wait_screen("initial", "Switch to list view")["Switch to list view"])
        wait_screen("list", "Switch to cover view")
        local = import_comic(pages=3)
        controls = open_comic("local", local, 1)
        tap(controls["Next Page"])
        wait_screen("local-progress", "Page 2 of 3")
        close_reader(local)
        restart()
        wait_screen("local-reopened", local, "Switch to cover view")
        open_comic("reopened", local, 2)
        close_reader(local)
        require_offline()
        report("PASS clean offline install, shelf preference and page 2 after restart")
        work = Path(temp)
        report("Preparing empty loopback service and a separate synthetic comic")
        comic = make_comic(work)
        with temporary_hub(work) as (info, password, command):
            try:
                exercise(info, work, comic, password, command, local)
            finally:
                stop()
        trace(work)
    report("PASS temporary server, tunnels and data cleaned up")


if __name__ == "__main__":
    main()

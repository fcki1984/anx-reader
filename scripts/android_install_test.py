"""Local UI and generated comic helpers for a clean signed APK on a disposable emulator."""

import io
from pathlib import Path
import re
import subprocess
import time
import uuid
import zipfile
import xml.etree.ElementTree as ET

from install_fixture import COLORS, png

PACKAGE = "com.anxcye.anx_reader"


def adb(*args):
    return subprocess.check_output(["adb", *args], timeout=90)


def start():
    adb("shell", "am", "start", "-W", "-n", f"{PACKAGE}/.MainActivity")
    time.sleep(4)


def wait_screen(name, *expected):
    deadline = time.monotonic() + 55
    path = Path(f"android-install-{name}.xml")
    nodes = {}
    while time.monotonic() < deadline:
        time.sleep(1)
        # A failed dump must never reuse the previous screen.
        remote = "/sdcard/anx-install.xml"
        adb("shell", "rm", "-f", remote)
        try:
            adb("shell", "uiautomator", "dump", remote)
            raw = adb("exec-out", "cat", remote)
        except subprocess.CalledProcessError:
            continue
        if b"<hierarchy" not in raw:
            continue
        path.write_bytes(raw)
        nodes = {
            label.strip(): node.get("bounds")
            for node in ET.fromstring(raw).iter("node")
            if node.get("package") == PACKAGE
            for label in (node.get("content-desc") or node.get("text") or "").splitlines()
        }
        # Flutter may merge the page label into the jump button semantics.
        for label, bounds in list(nodes.items()):
            match = re.fullmatch(r"Go to page, (Page \d+ of \d+)", label)
            if match:
                nodes[match[1]] = bounds
        if all(label in nodes for label in expected):
            return nodes
    raise RuntimeError(f"{name} expected {expected}, found {list(nodes)}")


def tap(bounds):
    x, y, right, bottom = map(int, re.findall(r"\d+", bounds))
    adb("shell", "input", "tap", str((x + right) // 2), str((y + bottom) // 2))


def import_comic(*, pages):
    if not adb("get-serialno").startswith(b"emulator-"):
        raise RuntimeError("Cold share requires the disposable Android emulator")

    title = "share-" + uuid.uuid4().hex[:8]
    name = title + ".cbz"
    archive = io.BytesIO()
    with zipfile.ZipFile(archive, "w") as cbz:
        for page in range(pages):
            cbz.writestr(f"{page}.png", png(COLORS[page]))

    downloads = "content://media/external/downloads"
    mime = "application/vnd.comicbook+zip"
    adb("shell", "content", "insert", "--uri", downloads,
        "--bind", f"_display_name:s:{name}", "--bind", f"mime_type:s:{mime}",
        "--bind", "relative_path:s:Download/")
    rows = adb("shell", "content", "query", "--uri", downloads,
               "--projection", "_id", "--where", f"\"_display_name='{name}'\"")
    ids = re.findall(rb"\b_id=(\d+)\b", rows)
    if len(ids) != 1:
        raise RuntimeError(f"MediaStore did not create one share fixture: {rows!r}")
    uri = downloads + "/" + ids[0].decode()

    def send():
        adb("shell", "am", "start", "-W", "-n", f"{PACKAGE}/.MainActivity",
            "-a", "android.intent.action.SEND", "-t", mime,
            "--grant-read-uri-permission", "-d", uri,
            "--eu", "android.intent.extra.STREAM", uri)

    def check_shelf(stage):
        nodes = wait_screen(stage, title)
        if "Cancel" in nodes or "Import 1 book" in nodes:
            raise RuntimeError(f"{stage} still has a pending import")
        tree = ET.parse(f"android-install-{stage}.xml")
        count = sum(
            title in (node.get("content-desc") or node.get("text") or "").splitlines()
            for node in tree.iter("node") if node.get("package") == PACKAGE
        )
        if count != 1:
            raise RuntimeError(f"{stage} expected one imported comic, found {count}")

    try:
        subprocess.run(["adb", "shell", "-T", "content", "write", "--uri", uri],
                       input=archive.getvalue(), check=True, timeout=30)
        assert adb("exec-out", "content", "read", "--uri", uri) == archive.getvalue()
        adb("shell", "am", "force-stop", PACKAGE)
        send()
        cold = wait_screen("share-cold", name, "1 book selected", "Import 1 book")
        tap(cold["Import 1 book"])
        check_shelf("share-imported")
        # A user-initiated repeat after the dialog closed is a separate intent.
        send()
        repeat = wait_screen("share-repeat", name, "Duplicate File", "Cancel")
        tap(repeat["Cancel"])
        check_shelf("share-cancelled")
        assert adb("exec-out", "content", "read", "--uri", uri) == archive.getvalue()
        print("Android signed cold share: PASS one import, explicit repeat, original retained")
    finally:
        adb("shell", "content", "delete", "--uri", uri)
    return title


def open_comic(name, title, page):
    tap(wait_screen(f"{name}-shelf", title)[title])
    # The reader hides its controls. A centre tap reveals the semantic page label.
    time.sleep(4)
    sizes = re.findall(rb"(\d+)x(\d+)", adb("shell", "wm", "size"))
    width, height = map(int, sizes[-1])
    adb("shell", "input", "tap", str(width // 2), str(height // 2))
    action = "Previous Page" if page == 3 else "Next Page"
    controls = wait_screen(f"{name}-read", f"Page {page} of 3", action)
    if "Couldn’t load this page" in controls:
        raise RuntimeError(f"{name}: unreadable comic")
    Path(f"android-install-{name}-read.png").write_bytes(adb("exec-out", "screencap", "-p"))
    return controls


def require_offline():
    if adb("shell", "settings", "get", "global", "airplane_mode_on").strip() != b"1":
        raise RuntimeError("Airplane mode was not enabled")
    connectivity = adb("shell", "dumpsys", "connectivity")
    if not re.search(rb"Active default network:\s*none\b", connectivity, re.I):
        raise RuntimeError("Cannot verify absence of an active Android network")

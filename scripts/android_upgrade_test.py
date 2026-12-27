"""Upgrade a signed release in place on the disposable API 36 CI emulator."""

import io
import os
from pathlib import Path
import re
import subprocess
import sys
import time
import uuid
import zipfile
import xml.etree.ElementTree as ET

from upgrade_fixture import COLORS, png

PACKAGE = "com.anxcye.anx_reader"


def adb(*args):
    return subprocess.check_output(["adb", *args], timeout=90)


def installed_build():
    package_info = adb("shell", "dumpsys", "package", PACKAGE)
    match = re.search(rb"\bversionCode=(\d+)", package_info)
    if not match:
        raise RuntimeError("Cannot verify installed versionCode")
    return int(match.group(1))


def start():
    adb("shell", "am", "start", "-W", "-n", f"{PACKAGE}/.MainActivity")
    time.sleep(4)


def wait_screen(name, *expected, retry_after_update=None):
    deadline = time.monotonic() + 55
    path = Path(f"android-upgrade-{name}.xml")
    nodes = {}
    dismissed_update = False
    while time.monotonic() < deadline:
        time.sleep(1)
        # A failed dump must never reuse the previous screen.
        remote = "/sdcard/anx-upgrade.xml"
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
        # Older releases can announce a newer version while their shelf
        # remains visible to UIAutomator behind the modal.
        if {"New version!", "Cancel"} <= nodes.keys() and (
            "Via GitHub" in nodes or "Open release on GitHub" in nodes
        ):
            tap(nodes["Cancel"])
            dismissed_update = True
            continue
        if all(label in nodes for label in expected):
            return nodes
        # The modal may also have intercepted a tap after the prior dump.
        if dismissed_update and retry_after_update in nodes:
            tap(nodes[retry_after_update])
            dismissed_update = False
    raise RuntimeError(f"{name} expected {expected}, found {list(nodes)}")


def tap(bounds):
    x, y, right, bottom = map(int, re.findall(r"\d+", bounds))
    adb("shell", "input", "tap", str((x + right) // 2), str((y + bottom) // 2))


def import_comic(pages=1):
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
        tree = ET.parse(f"android-upgrade-{stage}.xml")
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
    Path(f"android-upgrade-{name}-read.png").write_bytes(adb("exec-out", "screencap", "-p"))
    return controls


def require_offline():
    if adb("shell", "settings", "get", "global", "airplane_mode_on").strip() != b"1":
        raise RuntimeError("Airplane mode was not enabled")
    connectivity = adb("shell", "dumpsys", "connectivity")
    if not re.search(rb"Active default network:\s*none\b", connectivity, re.I):
        raise RuntimeError("Cannot verify absence of an active Android network")


def main(old, new, version):
    if os.environ.get("GITHUB_ACTIONS") != "true" or not adb(
        "get-serialno"
    ).startswith(b"emulator-"):
        raise RuntimeError("This test requires the disposable CI emulator")

    if old == "stable2017.apk":
        try:
            adb("shell", "cmd", "connectivity", "airplane-mode", "enable")
            adb("shell", "svc", "wifi", "disable")
            adb("shell", "svc", "data", "disable")
            time.sleep(3)
            require_offline()
            upgrade_path("stable2017", old, [(new, version)], previous="2.0.17")
            require_offline()
        finally:
            adb("shell", "am", "force-stop", PACKAGE)
            adb("shell", "cmd", "connectivity", "airplane-mode", "disable")
            adb("shell", "svc", "wifi", "enable")
            adb("shell", "svc", "data", "enable")
        return

    # Test the direct upgrade separately from the preview chain. Each
    # fixture starts from a clean install on this disposable emulator.
    upgrade_path("stable2016", "stable2016.apk", [(new, version)], previous="2.0.16")
    upgrade_path("stable2015", "stable2015.apk", [(new, version)], previous="2.0.15")
    upgrade_path("stable2014", "stable2014.apk", [(new, version)], previous="2.0.14")
    upgrade_path("stable2013", "stable2013.apk", [(new, version)], previous="2.0.13")
    upgrade_path("stable2012", "stable2012.apk", [(new, version)], previous="2.0.12")
    upgrade_path("stable2011", "stable2011.apk", [(new, version)], previous="2.0.11")
    upgrade_path("stable2010", "stable2010.apk", [(new, version)], previous="2.0.10")
    upgrade_path("stable209", "stable209.apk", [(new, version)], previous="2.0.9")
    upgrade_path("stable208", "stable208.apk", [(new, version)], previous="2.0.8")
    upgrade_path("stable207", "stable207.apk", [(new, version)], previous="2.0.7")
    upgrade_path("stable206", "stable206.apk", [(new, version)], previous="2.0.6")
    upgrade_path("stable205", "stable205.apk", [(new, version)], previous="2.0.5")
    upgrade_path("stable204", "stable204.apk", [(new, version)], previous="2.0.4")
    upgrade_path("stable203", "stable203.apk", [(new, version)], previous="2.0.3")
    upgrade_path("stable202", "stable202.apk", [(new, version)], previous="2.0.2")
    upgrade_path("stable201", "stable201.apk", [(new, version)], previous="2.0.1")
    upgrade_path("stable200", "stable200.apk", [(new, version)], previous="2.0.0")
    upgrade_path("stable", "stable1195.apk", [(new, version)])
    upgrade_path("preview", old, [
        ("rc1.apk", "2.0.0-rc.1"),
        ("rc2.apk", "2.0.0-rc.2"),
        (new, version),
    ])


def upgrade_path(name, old, upgrades, previous="1.19.5"):
    adb("uninstall", PACKAGE)
    adb("install", old)
    start()
    tap(wait_screen(f"{name}-welcome", "Skip")["Skip"])
    tap(wait_screen(f"{name}-initial", "Switch to list view",
                    retry_after_update="Skip")["Switch to list view"])
    wait_screen(f"{name}-saved", "Switch to cover view",
                retry_after_update="Switch to list view")
    title = None
    if name == "stable2017":
        if installed_build() != 6865:
            raise RuntimeError("Incorrect 2.0.17 baseline")
        title = import_comic(pages=3)
        controls = open_comic("before", title, 1)
        tap(controls["Next Page"])
        wait_screen("before-progress", "Page 2 of 3")
        # First back dismisses reader controls, second returns to the shelf.
        adb("shell", "input", "keyevent", "KEYCODE_BACK")
        time.sleep(1)
        adb("shell", "input", "keyevent", "KEYCODE_BACK")
        wait_screen("before-close", title, "Switch to cover view")
    # The bundled version in reading.16 omitted the preview suffix.
    final_version = upgrades[-1][1]
    for index, (apk, version) in enumerate(upgrades):
        adb("shell", "am", "force-stop", PACKAGE)
        old_build = installed_build()
        adb("install", "-r", apk)
        new_build = installed_build()
        if name == "stable2017" and new_build != int(os.environ["EXPECTED_BUILD"]):
            raise RuntimeError("Installed APK does not match the candidate build number")
        if new_build <= old_build:
            raise RuntimeError(f"{name} did not upgrade from {old_build} to {new_build}")
        print(f"Android {name} versionCode: {old_build} -> {new_build}")
        start()
        if index == len(upgrades) - 1:
            # 2.0.17+ keeps the shelf reachable and shows an inline update banner.
            banner_label = f"What's New · {version}"
            shelf = wait_screen(
                f"{name}-{version}-banner",
                "Switch to cover view",
                "Import books",
                banner_label,
            )
            tap(shelf[banner_label])
        notes = wait_screen(
            f"{name}-{version}-notes", f"Updated from {previous}",
            f"Welcome to {version}", "OK",
        )
        Path(f"android-upgrade-{name}-{version}.png").write_bytes(
            adb("exec-out", "screencap", "-p")
        )
        tap(notes["OK"])
        wait_screen(f"{name}-{version}-home", "Switch to cover view", "Import books")
        previous = version
    adb("shell", "am", "force-stop", PACKAGE)
    start()
    home = wait_screen(f"{name}-reopen", "Switch to cover view", "Import books")
    if "OK" in home or "Skip" in home or f"What's New · {final_version}" in home:
        raise RuntimeError("Upgrade notice reappeared on second launch")
    if title:
        open_comic("after", title, 2)
        print("Android offline upgrade: PASS retained private comic and resumed page 2 of 3")
    print(f"Android signed upgrade: PASS {name} from {old} to {previous}, saved shelf and relaunch")


if __name__ == "__main__":
    main(*sys.argv[1:])

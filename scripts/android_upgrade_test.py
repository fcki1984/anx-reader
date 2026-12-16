"""Upgrade a signed release in place on the disposable API 34 CI emulator."""

import os
from pathlib import Path
import re
import subprocess
import sys
import time
import xml.etree.ElementTree as ET

PACKAGE = "com.anxcye.anx_reader"


def adb(*args):
    return subprocess.check_output(["adb", *args], timeout=90)


def start():
    adb("shell", "am", "start", "-W", "-n", f"{PACKAGE}/.MainActivity")
    time.sleep(4)


def wait_screen(name, *expected):
    deadline = time.monotonic() + 55
    path = Path(f"android-upgrade-{name}.xml")
    nodes = {}
    while time.monotonic() < deadline:
        time.sleep(1)
        # A failed dump must never reuse the previous screen.
        remote = "/sdcard/anx-upgrade.xml"
        adb("shell", "rm", "-f", remote)
        adb("shell", "uiautomator", "dump", remote)
        raw = adb("exec-out", "cat", remote)
        if b"<hierarchy" not in raw:
            continue
        path.write_bytes(raw)
        nodes = {
            label.strip(): node.get("bounds")
            for node in ET.fromstring(raw).iter("node")
            if node.get("package") == PACKAGE
            for label in (node.get("content-desc") or node.get("text") or "").splitlines()
        }
        if all(label in nodes for label in expected):
            return nodes
    raise RuntimeError(f"{name} expected {expected}, found {list(nodes)}")


def tap(bounds):
    x, y, right, bottom = map(int, re.findall(r"\d+", bounds))
    adb("shell", "input", "tap", str((x + right) // 2), str((y + bottom) // 2))


def main(old, new, version):
    if os.environ.get("GITHUB_ACTIONS") != "true" or not adb(
        "get-serialno"
    ).startswith(b"emulator-"):
        raise RuntimeError("This test requires the disposable CI emulator")

    # The preceding clean-install check used the new APK. Start the upgrade
    # fixture with reading.16, and retain its data across the replacement.
    adb("uninstall", PACKAGE)
    adb("install", old)
    start()
    tap(wait_screen("welcome", "Skip")["Skip"])
    tap(wait_screen("initial", "Switch to list view")["Switch to list view"])
    wait_screen("saved", "Switch to cover view")
    adb("shell", "am", "force-stop", PACKAGE)
    adb("install", "-r", "rc1.apk")
    start()
    # The bundled version in reading.16 omitted the preview suffix.
    notes = wait_screen("rc1", "Updated from 1.19.5", "Welcome to 2.0.0-rc.1", "OK")
    tap(notes["OK"])
    wait_screen("rc1-home", "Switch to cover view", "Import books")
    adb("shell", "am", "force-stop", PACKAGE)
    adb("install", "-r", new)
    start()
    notes = wait_screen("notes", "Updated from 2.0.0-rc.1", f"Welcome to {version}", "OK")
    Path("android-upgrade.png").write_bytes(adb("exec-out", "screencap", "-p"))
    tap(notes["OK"])
    wait_screen("home", "Switch to cover view", "Import books")
    adb("shell", "am", "force-stop", PACKAGE)
    start()
    home = wait_screen("reopen", "Switch to cover view", "Import books")
    if "OK" in home or "Skip" in home:
        raise RuntimeError("Upgrade screen reappeared on second launch")
    print("Android signed upgrade: PASS reading.16 through RC1, release notes, saved shelf and relaunch")


if __name__ == "__main__":
    main(*sys.argv[1:])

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


def main(old, new, version):
    if os.environ.get("GITHUB_ACTIONS") != "true" or not adb(
        "get-serialno"
    ).startswith(b"emulator-"):
        raise RuntimeError("This test requires the disposable CI emulator")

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
    # The bundled version in reading.16 omitted the preview suffix.
    final_version = upgrades[-1][1]
    for index, (apk, version) in enumerate(upgrades):
        adb("shell", "am", "force-stop", PACKAGE)
        old_build = installed_build()
        adb("install", "-r", apk)
        new_build = installed_build()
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
    print(f"Android signed upgrade: PASS {name} from {old} to {previous}, saved shelf and relaunch")


if __name__ == "__main__":
    main(*sys.argv[1:])

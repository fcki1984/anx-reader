"""Drive the installed release through the Windows accessibility tree on a disposable runner."""

from contextlib import contextmanager, closing
from datetime import datetime, timezone
import hashlib
import json
import os
from pathlib import Path
import sqlite3
import subprocess
import sys
import tempfile
import time
import zipfile

from install_fixture import check, DATE, png, report_reader_fault
from install_cloud_fixture import (
    check_empty_hub, progress_received, read_json, require, rows, scope_for, temporary_hub, trace, wait,
)

NEXT = "flutter.__anxLibrary.next"
CLOUD_TITLE = "CI Cloud EPUB"
LOCAL_TITLE = "CI Local EPUB"


def check_session(prefs, info, hub, *, local=False):
    scope = scope_for(info)
    prefix = f"flutter.__anxLibrary.{scope}."
    require(NEXT not in prefs if local else prefs.get(NEXT) == scope, "Wrong next library")
    require("flutter.anxCloudInfo" not in prefs and not prefs.get("flutter.cloudSyncEnabled"),
            "Login leaked into local settings")
    config = json.loads(prefs[prefix + "anxCloudInfo"])
    require(all(config.get(key) == value for key, value in info.items()) and
            prefs.get(prefix + "cloudSyncEnabled") is True and config.get("token"),
            "Missing or misbound cloud session")
    token_hash = hashlib.sha256(config["token"].encode()).hexdigest()
    devices = rows(hub, "SELECT device_id,platform,token_hash FROM devices WHERE revoked_at_ms IS NULL")
    require(devices == [(config["deviceId"], "windows", token_hash)] and
            config["deviceId"] == prefs.get("flutter.__anxLibrary.device"), "Wrong active device")
    return token_hash


def check_empty(root, info, hub):
    cloud = root / "anx-cloud" / scope_for(info)
    db = cloud / "databases/app_database.db"
    require(not db.samefile(root / "databases/app_database.db"), "Cloud reused local database")
    for table in ("tb_books", "tb_notes", "tb_reading_time"):
        require(not rows(db, f"SELECT 1 FROM {table} LIMIT 1"), f"Unexpected data in {table}")
    check_empty_hub(hub)
    require(not any((cloud / "file").iterdir()), "Original was copied without selection")
    check(root, 3)
    print("PASS empty cloud on device and server, original untouched", flush=True)


def make_epub(path, title):
    with zipfile.ZipFile(path, "x") as book:
        book.writestr("mimetype", "application/epub+zip")
        book.writestr("META-INF/container.xml", """<container version="1.0"
 xmlns="urn:oasis:names:tc:opendocument:xmlns:container"><rootfiles>
 <rootfile full-path="book.opf" media-type="application/oebps-package+xml"/>
 </rootfiles></container>""")
        book.writestr("book.opf", f"""<package xmlns="http://www.idpf.org/2007/opf"
 version="3.0" unique-identifier="id"><metadata xmlns:dc="http://purl.org/dc/elements/1.1/">
 <dc:title>{title}</dc:title><dc:language>en</dc:language><dc:identifier id="id">ci</dc:identifier>
 <meta property="dcterms:modified">2024-01-03T11:40:00Z</meta></metadata>
 <manifest><item id="page" href="page.xhtml" media-type="application/xhtml+xml"/>
 <item id="nav" properties="nav" href="nav.xhtml" media-type="application/xhtml+xml"/></manifest>
 <spine><itemref idref="page"/></spine></package>""")
        book.writestr("nav.xhtml", """<html xmlns="http://www.w3.org/1999/xhtml"
 xmlns:epub="http://www.idpf.org/2007/ops"><head><title>Contents</title></head>
 <body><nav epub:type="toc"><ol><li><a href="page.xhtml">Chapter</a></li></ol></nav></body></html>""")
        book.writestr("page.xhtml", f"""<html xmlns="http://www.w3.org/1999/xhtml">
 <head><title>{title}</title></head><body><h1>{title}</h1>
 {'<p>Reading this chapter in the isolated Windows library.</p>' * 100}</body></html>""")


class Reader:
    def __init__(self, process):
        self.process = process
        self.node_count = 0
        self.window = wait("foreground Flutter window", self.find_window)
        win32gui.ShowWindow(self.window.handle, win32con.SW_MAXIMIZE)
        self.window.set_focus()
        time.sleep(0.8)

    def alive(self):
        # PowerShell owns the first process. Later launches use subprocess.Popen.
        running = (self.process.poll() is None if hasattr(self.process, "poll")
                   else self.process.is_running())
        require(running, "Installed reader exited unexpectedly")

    def find_window(self):
        self.alive()
        for window in Desktop(backend="uia").windows(process=self.process.pid, visible_only=True):
            if window.rectangle().width() > 350:
                return window

    def foreground(self):
        self.alive()
        require(win32gui.GetForegroundWindow() == self.window.handle, "Lost focus before input")

    def find(self, label):
        self.alive()
        # Flutter merges titles and subtitles in accessible navigation elements.
        # Discard hidden routes. Never print labels, field values or screenshots.
        try:
            nodes = self.window.descendants()
            self.node_count = len(nodes)
            visible = [node for node in nodes if node.is_visible() and
                       node.is_enabled() and node.rectangle().width() > 0]
            if label in ("Anx Cloud URL", "Password"):
                # Flutter can expose the prefilled URL as an edit's name on re-login.
                fields = [node for node in visible if node.element_info.control_type == "Edit"]
                if len(fields) == 3:
                    fields.sort(key=lambda node: node.rectangle().top)
                    return fields[0 if label == "Anx Cloud URL" else -1]
            return self.named(visible, label)
        except (COMError, ElementNotFoundError):
            # A Flutter route transition can retire a node mid-query.
            return None

    @staticmethod
    def named(nodes, label):
        for node in nodes:
            raw = node.element_info.name or ""
            # Icon-only buttons can expose their tooltip as UIA HelpText.
            if not raw:
                element = getattr(node.element_info, "element", None)
                raw = getattr(element, "CurrentHelpText", "") or ""
            labels = [" ".join(raw.split()), *(line.strip() for line in raw.splitlines())]
            if label == "Sync":
                if "Sync" in labels:
                    return node
                continue
            if any(name == label or name.startswith((label + " ", label + ",")) or
                   (label in ("Using this device’s library", "Connect to a cloud library",
                              "Sign in again or change cloud library", "Use the local library on next launch")
                    and label in name) or
                   (label == "Cloud connection enabled" and label in name)
                   for name in labels):
                return node

    def element(self, label):
        try:
            return wait("UI " + label, lambda: self.find(label),20)
        except RuntimeError as error:
            visible = self.window.descendants()
            matches = [(x.element_info.control_type, x.is_visible(), x.is_enabled(), str(x.rectangle()))
                       for x in visible if label in (x.element_info.name or "")]
            known = ("Sync", "Theme", "Appearance", "Reading", "Cloud connection enabled",
                     "Using this device’s library", "Using the cloud library", "Cloud copies on this device",
                     "Sync preferences", "Connect to a cloud library", "Preview cloud library", "Sync details",
                     "Switch to cover view", "Settings", "Sign in again or change cloud library")
            # No labels, field values, or screenshots. Only static fixture states.
            print("Visible state flags", [idx for idx,name in enumerate(known) if self.find(name)], flush=True)
            raise RuntimeError(f"{error}. Tree nodes: {self.node_count}, candidate controls: {matches}") from None

    def click(self, label):
        node = self.element(label)
        self.foreground()
        if label in ("Settings", "Sync"):
            print("Desktop target", label, node.element_info.control_type, node.rectangle(), flush=True)
        node.click_input()
        time.sleep(0.5)

    def field(self, label, value):
        self.click(label)
        self.foreground()
        # Use the runner's private clipboard so URL punctuation is layout-independent.
        win32clipboard.OpenClipboard()
        try:
            win32clipboard.EmptyClipboard()
            win32clipboard.SetClipboardText(value, win32con.CF_UNICODETEXT)
        finally:
            win32clipboard.CloseClipboard()
        try:
            keyboard.send_keys("^a^v", pause=0.1)
            time.sleep(0.4)
            if label == "Anx Cloud URL":
                # Empty first so an ignored copy cannot validate a stale paste.
                win32clipboard.OpenClipboard()
                try:
                    win32clipboard.EmptyClipboard()
                finally:
                    win32clipboard.CloseClipboard()
                self.foreground()
                keyboard.send_keys("^a^c", pause=0.1)
                time.sleep(0.3)
                win32clipboard.OpenClipboard()
                try:
                    require(win32clipboard.IsClipboardFormatAvailable(win32con.CF_UNICODETEXT)
                            and win32clipboard.GetClipboardData(win32con.CF_UNICODETEXT) == value,
                            "Incorrect URL in the login dialog")
                finally:
                    win32clipboard.CloseClipboard()
        finally:
            win32clipboard.OpenClipboard()
            try:
                win32clipboard.EmptyClipboard()
            finally:
                win32clipboard.CloseClipboard()

    def sync_settings(self):
        # Wait until the actual settings list opens, not just the shelf's Sync tooltip.
        import re
        import win32api
        def state():
            log=profile/"anx_reader.log"
            errors=([line for line in log.read_text(encoding="utf-8",errors="replace").splitlines()
                     if line.startswith("SEVERE")] if log.exists() else [])
            for line in errors[-2:]:
                # Only known categories and locations, no messages or arbitrary data.
                print("Error class",re.findall(r"[a-zA-Z]{1,28}(?:Exception|Error)",line)[:4],
                      "locations",re.findall(r"(?:[a-z_]+\.dart:\d+|#[0-4]\s+[a-zA-Z_.]+)",line)[:5])
            dc=win32gui.GetDC(0)
            try:
                sample=[win32gui.GetPixel(dc,x,y) for y in range(50,665,7) for x in range(138,945,7)]
            finally:
                win32gui.ReleaseDC(0,dc)
            print("Synthetic cover samples",sample.count(0x9320de),"screen colors",len(set(sample)),
                  "cursor",win32api.GetCursorPos(),"display",win32api.GetSystemMetrics(0),
                  win32api.GetSystemMetrics(1),"tree",len(self.window.descendants()),
                  "shelf",bool(self.find("Sync details")),"categories",bool(self.find("Appearance")),
                  "errors",len(errors),flush=True)
        for attempt in range(4):
            node=self.element("Settings")
            self.foreground()
            r=node.rectangle()
            xy=((r.left+r.right)//2, r.top+16)
            print("Settings rail",r, "window",self.window.rectangle(),"attempt",attempt,flush=True)
            if attempt==0:
                state()
                win32api.SetCursorPos(xy)
                time.sleep(0.25)
                self.foreground()
                print("On app",win32gui.GetAncestor(win32gui.WindowFromPoint(xy),2)==self.window.handle)
                win32api.mouse_event(win32con.MOUSEEVENTF_LEFTDOWN,0,0,0,0)
                time.sleep(0.08)
                win32api.mouse_event(win32con.MOUSEEVENTF_LEFTUP,0,0,0,0)
            elif attempt==1:
                node.click_input()
            elif attempt==2:
                win32gui.ShowWindow(self.window.handle,win32con.SW_RESTORE)
                win32gui.MoveWindow(self.window.handle,12,10,940,630,True)
                time.sleep(0.8)
                if self.find("Appearance"): break
                self.click("Settings")
            else:
                if self.find("Switch to cover view"):
                    self.click("Switch to cover view")
                    print("Toggled shelf",bool(self.find("Switch to list view")),flush=True)
                    if self.find("Switch to list view"): self.click("Switch to list view")
                self.click("Settings")
            time.sleep(0.5)
            state()
            if self.find("Appearance"): break
        assert self.find("Appearance"),"Windows settings list did not appear"
        self.click("Sync")

    def login(self, info, password, again=False):
        self.sync_settings()
        if not again:
            self.element("Using this device’s library")
        self.click("Sign in again or change cloud library" if again else "Connect to a cloud library")
        self.element("Preview cloud library")
        self.field("Anx Cloud URL", info["url"])
        self.field("Password", password)
        self.click("Preview cloud library")
        self.element("Books 0 · 0.0 MB")
        self.click("Open cloud library on next launch")
        self.element("Library selection saved.")

    def profile(self, expected):
        self.alive()
        browsers = []
        for child in psutil.Process(self.process.pid).children(recursive=True):
            try:
                if child.name().lower() != "msedgewebview2.exe":
                    continue
                args = child.cmdline()
                if any(arg.startswith("--type=") for arg in args):
                    continue
                paths = [arg.split("=", 1)[1] for arg in args if arg.startswith("--user-data-dir=")]
                require(len(paths) == 1, "WebView2 used an implicit data directory")
                browsers.append(Path(paths[0]).resolve())
            except psutil.NoSuchProcess:
                continue
        return profile_matches(browsers, expected)


def profile_matches(browsers, expected):
    # WebView2 may append its own EBWebView leaf. Parent-prefix tests alone
    # would accept the cloud folder as the local profile.
    expected = expected.resolve()
    for path in browsers:
        require(path in (expected, expected / "EBWebView"), "Unexpected WebView2 user-data-dir")
    return bool(browsers) and all(path.is_dir() for path in browsers)


@contextmanager
def reader(install, tmp):
    env = dict(os.environ, TMP=str(tmp), TEMP=str(tmp))
    require("WEBVIEW2_USER_DATA_FOLDER" not in env, "External WebView2 folder override")
    env["WEBVIEW2_ADDITIONAL_BROWSER_ARGUMENTS"] = (
        "--disable-background-networking --disable-component-update --disable-sync "
        "--proxy-server=http://127.0.0.1:9 --proxy-bypass-list=localhost;127.0.0.1")
    with subprocess.Popen([str(install / "anx_reader.exe")], cwd=install, env=env) as process:
        try:
            ui = Reader(process)
            yield ui
            ui.alive()
            win32gui.PostMessage(ui.window.handle, win32con.WM_CLOSE, 0, 0)
            code = process.wait(timeout=40)
            require(code == 0, f"Installed reader exited with code {code} (0x{code & 0xFFFFFFFF:08X})")
            print("PASS installed reader closed with exit code 0", flush=True)
        finally:
            if process.poll() is None:
                process.kill()
                process.wait(timeout=10)
            elif process.returncode:
                report_reader_fault(process.pid)


def open_epub(install, tmp, library, title, expected, authenticated=None):
    db = library / "databases/app_database.db"
    with reader(install, tmp) as ui:
        if authenticated:
            authenticated()
        ui.click(title)
        wait(f"{title} spawned WebView2 with the expected --user-data-dir",
             lambda: ui.profile(expected))
        wait(f"{title} wrote a real EPUB location", lambda: rows(db,
             "SELECT 1 FROM tb_books WHERE title=? AND last_read_position LIKE 'epubcfi(%'",
             (title,)))


def position_synced(cloud, hub):
    positions = rows(cloud / "databases/app_database.db",
                     "SELECT last_read_position FROM tb_books WHERE title=? AND is_deleted=0",
                     (CLOUD_TITLE,))
    if len(positions) != 1 or not positions[0][0].startswith("epubcfi("):
        return False
    return rows(hub, "SELECT last_read_position FROM books WHERE title=? AND is_deleted=0",
                (CLOUD_TITLE,)) == positions


def run_cloud(root, install, tmp, work):
    prefs_file = root / "shared_preferences.json"
    hub = work / "hub/db/anx_cloud.db"

    def authenticated(*, first_pull=False):
        offset = len(trace(work))
        expected = {"api/sync/pull 200"}
        if not first_pull:
            expected.update({"api/sync/status 200", "api/events 200", "api/sync/progress 200"})

        def verify():
            wait("first empty cloud pull" if first_pull else "fresh authenticated request after restart",
                 lambda: any(line in expected for line in trace(work)[offset:]))
        return verify

    with temporary_hub(work, install) as (info, password, command):
        scope = scope_for(info)
        cloud = root / "anx-cloud" / scope
        prefs = read_json(prefs_file)
        require(not cloud.exists() and NEXT not in prefs, "Expected an untouched local library")
        # Suppress the optional update check before launching this new library.
        # Do not set its selector, login, book count or any sync flag.
        prefs[f"flutter.__anxLibrary.{scope}.lastShowUpdate"] = datetime.now(timezone.utc).isoformat()
        prefs_file.write_text(json.dumps(prefs), encoding="utf-8")
        with reader(install, tmp) as ui:
            ui.login(info, password)
        before = check_session(read_json(prefs_file), info, hub)
        require(trace(work).count("api/auth/login 200") == 2, "Expected preview and explicit sign-in")
        check(root, 3)

        verify = authenticated(first_pull=True)
        with reader(install, tmp) as ui:
            verify()
            ui.element("There are no books.")
            ui.sync_settings()
            ui.element("Cloud connection enabled")
        check_empty(root, info, hub)
        require(check_session(read_json(prefs_file), info, hub) == before, "Changed session after restart")

        verify = authenticated()
        with reader(install, tmp) as ui:
            verify()
            ui.login(info, password, again=True)
        after = check_session(read_json(prefs_file), info, hub)
        require(after != before and trace(work).count("api/auth/login 200") == 4,
                "Re-login did not refresh the existing device")
        check_empty(root, info, hub)
        make_epub(work / "cloud.epub", CLOUD_TITLE)
        command("seed")
        wait("server-only EPUB after empty-library proof", lambda: "seeded" in trace(work))
        require(rows(hub, "SELECT last_read_position FROM books") == [("",)],
                "The seeded book already has a position")
        offset = len(trace(work))
        open_epub(install, tmp, cloud, CLOUD_TITLE, tmp / "anx-cloud" / scope, authenticated())

        verify = authenticated()
        with reader(install, tmp) as ui:
            verify()
            ui.sync_settings()
            ui.element("Cloud connection enabled")
            wait("hub received this reader's precise EPUB CFI",
                 lambda: position_synced(cloud, hub) and progress_received(work, offset), 90)
            ui.click("Use the local library on next launch")
            ui.element("Library selection saved.")
        require(check_session(read_json(prefs_file), info, hub, local=True) == after,
                "Lost refreshed session when returning to local")
        require(rows(hub, "SELECT title FROM books") == [(CLOUD_TITLE,)] and
                rows(cloud / "databases/app_database.db", "SELECT title FROM tb_books") == [(CLOUD_TITLE,)],
                "Cloud included local content")
        require(position_synced(cloud, hub), "Returning to local changed cloud progress")
        require(trace(work).count("api/auth/login 200") == 4, "Unexpected additional login")
        check(root, 3)
    print("PASS signed in, restarted, signed in again, verified session and selected local", flush=True)


def local_probe(root, install, tmp):
    # Only after the old comic was reopened and verified with the hub stopped.
    check(root, 3)
    book = root / "file/local-probe.epub"
    make_epub(book, LOCAL_TITLE)
    (root / "cover/local-probe.png").write_bytes(png("589848"))
    database = root / "databases/app_database.db"
    with closing(sqlite3.connect(database.as_uri() + "?mode=rw", uri=True)) as db, db:
        db.execute("""INSERT INTO tb_books (title,cover_path,file_path,last_read_position,
                   reading_percentage,author,is_deleted,description,create_time,update_time,
                   group_id,file_md5) VALUES (?,?,?,'',0,'CI',0,'Synthetic',?,?,0,?)""",
                   (LOCAL_TITLE, "cover/local-probe.png", "file/local-probe.epub", DATE, DATE,
                    hashlib.md5(book.read_bytes()).hexdigest()))
    open_epub(install, tmp, root, LOCAL_TITLE, tmp)
    require(NEXT not in read_json(root / "shared_preferences.json"), "Reopened wrong library")
    print("PASS separate local WebView2 profile after offline return", flush=True)


def first_launch(root, installed, pid, expected):
    process = psutil.Process(pid)
    require(Path(process.exe()).samefile(installed / "anx_reader.exe"),
            "First launch did not use this installation")
    ui = Reader(process)
    ui.element("Welcome to Anx Reader")
    ui.click("Skip")
    ui.element("There are no books.")
    ui.click("Switch to list view")
    ui.element("Switch to cover view")

    def saved():
        try:
            prefs = read_json(root / "shared_preferences.json")
        except (FileNotFoundError, json.JSONDecodeError):
            return False
        return (prefs.get("flutter.lastAppVersion") == expected and
                prefs.get("flutter.bookshelfListView") is True and NEXT not in prefs)

    wait("first launch saved the installed version and list preference", saved)


if __name__ == "__main__":
    require(sys.platform == "win32" and os.getenv("GITHUB_ACTIONS") == "true" and
            os.getenv("RUNNER_ENVIRONMENT") == "github-hosted", "Disposable Windows CI only")
    from pywinauto import Desktop, keyboard
    from pywinauto.findwindows import ElementNotFoundError
    from comtypes import COMError
    import psutil
    import win32clipboard
    import win32con
    import win32gui

    base = Path(os.environ["RUNNER_TEMP"]) / "anx-install"
    installed = base / "installed"
    profile = Path(os.environ["APPDATA"]) / "com.anxcye/anx_reader"
    temp = base / "browser"
    require((installed / "anx_reader.exe").is_file() and temp.is_dir(), "Missing clean installation")
    if len(sys.argv) == 4 and sys.argv[1] == "first":
        first_launch(profile, installed, int(sys.argv[2]), sys.argv[3])
        sys.exit(0)
    require(not any(p.info["name"] == "anx_reader.exe" for p in psutil.process_iter(["name"])),
            "A reader instance is already running")
    if sys.argv[1:] == ["cloud"]:
        with tempfile.TemporaryDirectory(dir=base) as scratch:
            run_cloud(profile, installed, temp, Path(scratch))
    elif sys.argv[1:] == ["local"]:
        local_probe(profile, installed, temp)
    else:
        raise ValueError("Expected first, cloud or local")

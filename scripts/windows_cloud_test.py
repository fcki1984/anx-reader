"""Drive the installed release through the Windows accessibility tree on a disposable runner."""

from contextlib import contextmanager, closing
import hashlib
import json
import os
import re
from pathlib import Path
import sqlite3
import subprocess
import sys
import tempfile
import time
import zipfile

from install_fixture import check, DATE, png, report_reader_fault
from install_cloud_fixture import (
    browser_progress_received, read_json, require, rows, scope_for, temporary_hub, trace, wait,
)

NEXT = "flutter.__anxLibrary.next"
CLOUD_TITLE = "CI Cloud EPUB"
LOCAL_TITLE = "CI Local EPUB"


def check_session(prefs, info, hub):
    scope = scope_for(info)
    prefix = f"flutter.__anxLibrary.online.{scope}."
    require(prefs.get(NEXT) == scope, "Wrong next library")
    require("flutter.anxCloudInfo" not in prefs and not prefs.get("flutter.cloudSyncEnabled"),
            "Login leaked into local settings")
    config = json.loads(prefs[prefix + "anxCloudInfo"])
    require(all(config.get(key) == value for key, value in info.items()) and config.get("token"),
            "Missing or misbound cloud session")
    token_hash = hashlib.sha256(config["token"].encode()).hexdigest()
    devices = rows(hub, "SELECT device_id,platform,token_hash FROM devices WHERE revoked_at_ms IS NULL")
    require(devices == [(config["deviceId"], "windows", token_hash)] and
            config["deviceId"] == prefs.get("flutter.__anxLibrary.device"), "Wrong active device")
    return token_hash


def check_local_separate(root):
    check(root, 3)
    require(rows(root / "databases/app_database.db",
                 "SELECT title FROM tb_books WHERE is_deleted=0") == [("CI offline comic",)],
            "Cloud selection changed the independent local library")
    print("PASS local library remains independent", flush=True)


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
        self.window.set_focus()
        time.sleep(0.8)
        # Enable Flutter accessibility before the first window resize.
        self.window.descendants()
        win32gui.ShowWindow(self.window.handle, win32con.SW_RESTORE)
        win32gui.MoveWindow(self.window.handle, 16, 8, 976, 672, True)
        time.sleep(0.5)

    def refresh(self):
        # If Windows still exposes the preceding page, re-query UIA after
        # a one-pixel resize. Never replay a click on the preceding page.
        self.foreground()
        rect = self.window.rectangle()
        win32gui.MoveWindow(self.window.handle, 16, 8, 975 if rect.width() == 976 else 976, 672, True)
        time.sleep(0.4)
        self.window = self.find_window()
        require(self.window, "No Flutter window after refresh")
        self.foreground()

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

    def find_button(self, label):
        self.alive()
        try:
            nodes = [node for node in self.window.descendants()
                     if node.is_visible() and node.is_enabled() and
                     node.rectangle().width() > 0 and
                     node.element_info.control_type == "Button"]
            return self.named(nodes, label)
        except (COMError, ElementNotFoundError):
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
                if "Sync" in labels or ("Anx Cloud" in raw and "Export/Import" in raw):
                    return node
                continue
            if any(name == label or name.startswith((label + " ", label + ",")) or
                   (label in ("Cloud connection enabled", "Using this device’s library",
                              "Connect to a cloud library", "Use the local library on next launch",
                              "Sign in again or change cloud library") and label in name)
                   for name in labels):
                return node

    def element(self, label):
        try:
            for _ in range(2):
                node = self.find(label)
                if node:
                    print("PASS UI", label, flush=True)
                    return node
                time.sleep(0.35)
            print("Refresh UIA for", label, flush=True)
            self.refresh()
            return wait("UI " + label, lambda: self.find(label))
        except RuntimeError as error:
            raise RuntimeError(f"{error}. Visible tree nodes: {self.node_count}") from None

    def click(self, label):
        node = self.element(label)
        self.foreground()
        node.click_input()
        time.sleep(0.5)

    def click_button(self, label):
        node = wait("Button " + label, lambda: self.find_button(label))
        self.foreground()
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
        self.click("Settings")
        appearance = self.element("Appearance")
        if self.find("Sync"):
            self.click("Sync")
            return
        # The nested detail navigator may be the only route exported to
        # UI Automation. Click the visible fourth row in the adjacent pane
        # on this fixed-scale hosted desktop. Require the real sync page.
        from pywinauto import mouse
        self.foreground()
        origin = win32gui.ClientToScreen(self.window.handle, (0, 0))
        left = appearance.rectangle().left - origin[0]
        require(350 < left < 420, "Expected the wide desktop settings page")
        point = (origin[0] + left - 136, origin[1] + 56 + 4 + 48 * 3 + 24)
        require(win32gui.GetAncestor(win32gui.WindowFromPoint(point), 2) == self.window.handle,
                "Sync category is not in this window")
        mouse.click(coords=point)
        time.sleep(0.6)
        if not (self.find("Using this device’s library") or self.find("Using the cloud library")):
            self.refresh()

    def open_cloud_login(self, *, again=False):
        if again:
            self.click("Library and account")
            self.click("Sign in again or change cloud library")
        else:
            self.click("Connect to a cloud library")

    def login(self, info, password, again=False):
        self.open_cloud_login(again=again)
        self.element("Preview cloud library")
        self.field("Anx Cloud URL", info["url"])
        self.field("Password", password)
        self.click("Preview cloud library")
        self.element("Books 1 ·")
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
    # Poison the process override on purpose. The runner must clear it so
    # LibraryWorkspace can select a separate profile for each library.
    env["WEBVIEW2_USER_DATA_FOLDER"] = str(tmp / "runner-override")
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


def check_epub_shutdown(library):
    # Only use known stage names, never emit file paths or arbitrary lines.
    log = (library / "anx_reader.log").read_text(encoding="utf-8", errors="replace")
    _, marker, shutdown = log.rpartition("[onWindowClose: hide window ")
    require(marker and shutdown.startswith("done in "), "Missing window close record")
    require("[onWindowClose: WebView2 exited normally]" in shutdown and
            "[onWindowClose: WebView2 exited unexpectedly]" not in shutdown and
            "[onWindowClose: WebView2 exit timed out]" not in shutdown and
            "[onWindowClose: WebView2 detach frame timed out]" not in shutdown and
            "[onWindowClose: forcing exit]" not in shutdown,
            "No orderly WebView2 shutdown for the active EPUB")
    elapsed = re.search(r"\[onWindowClose: dispose webview environment done in (\d+)ms\]", shutdown)
    require(elapsed and shutdown.index("[onWindowClose: WebView2 exited normally]") < elapsed.start(),
            "Profile was not released after WebView2 shutdown")
    print(f"PASS WebView2 exited normally before profile disposal ({elapsed[1]}ms)", flush=True)


def open_epub(install, tmp, library, title, expected, authenticated=None, *, linger=0):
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
        if linger:
            time.sleep(linger)
    check_epub_shutdown(library)
    require(rows(db, "SELECT 1 FROM tb_books WHERE title=? AND last_read_position LIKE 'epubcfi(%'",
                 (title,)), "Lost the saved EPUB location at shutdown")


def position_synced(cloud, hub):
    positions = rows(hub, "SELECT last_read_position FROM books WHERE title=? AND is_deleted=0",
                     (CLOUD_TITLE,))
    return len(positions) == 1 and positions[0][0].startswith("epubcfi(")


def run_cloud(root, install, tmp, work):
    prefs_file = root / "shared_preferences.json"
    hub = work / "hub/db/anx_cloud.db"

    with temporary_hub(work, install) as (info, password, command):
        scope = scope_for(info)
        cloud = root / "anx-online" / scope
        prefs = read_json(prefs_file)
        require(not cloud.exists() and NEXT not in prefs, "Expected an untouched local library")
        make_epub(work / "cloud.epub", CLOUD_TITLE)
        command("seed")
        wait("seeded synthetic cloud EPUB", lambda: "seeded" in trace(work))
        require(rows(hub, "SELECT title,last_read_position FROM books WHERE is_deleted=0") ==
                [(CLOUD_TITLE, "")],
                "The seeded EPUB already has a position")
        with reader(install, tmp) as ui:
            ui.login(info, password)
        check_session(read_json(prefs_file), info, hub)
        require(trace(work).count("api/auth/login 200") == 2, "Expected preview and explicit sign-in")
        check_local_separate(root)
        offset = len(trace(work))
        initial_position = rows(hub, "SELECT last_read_position FROM books WHERE title=?",
                                (CLOUD_TITLE,))[0][0]
        with reader(install, tmp) as ui:
            wait("first cloud catalog read", lambda: "api/books 200" in trace(work)[offset:])
            ui.click(CLOUD_TITLE)
            wait("cloud WebView2 uses a scoped online profile",
                 lambda: ui.profile(tmp / "anx-online" / scope))
            wait("cloud EPUB visit accepted", lambda: "api/books/opened 200" in trace(work)[offset:])
            wait("server delivered the EPUB to the Web reader",
                 lambda: "api/books/file 200" in trace(work)[offset:])
            ui.foreground()
            keyboard.send_keys("{RIGHT}", pause=0.1)
            changed = False
            deadline = time.monotonic() + 5
            while time.monotonic() < deadline:
                position = rows(hub, "SELECT last_read_position FROM books WHERE title=?",
                                (CLOUD_TITLE,))
                if position and position[0][0] and position[0][0] != initial_position:
                    changed = True
                    break
                time.sleep(0.25)
            if not changed:
                next_page = (ui.find("下一页 (→)") or ui.find("下一页") or
                             ui.find("Next (→)") or ui.find("Next page") or ui.find("Next"))
                require(next_page is not None, "Reader exposes no accessible next-page control")
                ui.foreground()
                next_page.click_input()
            wait("reader wrote EPUB progress to the server",
                 lambda: position_synced(cloud, hub) and browser_progress_received(work, offset), 90)
        require(not (cloud / "databases/app_database.db").exists(),
                "Online workspace mounted a local database")
        require(rows(hub, "SELECT title FROM books WHERE is_deleted=0") == [(CLOUD_TITLE,)],
                "The local library was copied to the server")
        check_local_separate(root)

        previous = check_session(read_json(prefs_file), info, hub)
        with reader(install, tmp) as ui:
            ui.login(info, password, again=True)
        current = check_session(read_json(prefs_file), info, hub)
        require(previous != current and trace(work).count("api/auth/login 200") == 4,
                "Re-login did not refresh the existing device session")
        print("PASS re-login refreshed the cloud session", flush=True)

        offset = len(trace(work))
        saved_position = rows(hub, "SELECT last_read_position FROM books WHERE title=?",
                              (CLOUD_TITLE,))[0][0]
        with reader(install, tmp) as ui:
            wait("cloud shelf loaded before outage", lambda: "api/books 200" in trace(work)[offset:])
            command("offline")
            offline_offset = len(trace(work))
            ui.click("Refresh")
            wait("offline cloud request rejected", lambda: any(
                line.startswith("offline api/") for line in trace(work)[offline_offset:]))
            ui.element("Can’t reach the cloud library. Reconnect to load the latest data from the server.")
            require(not any(line.endswith("200") for line in trace(work)[offline_offset:]),
                    "A cloud API operation succeeded while the fixture was offline")
            require(not (cloud / "databases/app_database.db").exists(),
                    "Offline cloud check created a local database")
            require(rows(hub, "SELECT last_read_position FROM books WHERE title=?",
                         (CLOUD_TITLE,)) == [(saved_position,)],
                    "Offline cloud operation changed server progress")
            command("online")
            reconnect_offset = len(trace(work))
            ui.element("Reconnect")
            ui.click("Reconnect")
            wait("reconnect loaded fresh cloud catalog", lambda: "api/books 200" in trace(work)[reconnect_offset:])
            ui.click("Library and account")
            ui.click("Use local library")
            ui.element("Your separate local library will open next time. Cloud data will stay on the server.")
            ui.click_button("Use local library")
            ui.element("Library selection saved.")
        require(NEXT not in read_json(prefs_file), "Did not explicitly select local library")
        require(position_synced(cloud, hub), "Returning to local changed cloud progress")
        require(trace(work).count("api/auth/login 200") == 4, "Unexpected login count after re-login")
        check_local_separate(root)
    print("PASS cloud preview, restart, EPUB progress, offline block, reconnect and explicit local return", flush=True)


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
    # Exercise both immediate close and a settled page on a warm local profile.
    for linger in (0, 2, 0):
        with closing(sqlite3.connect(database.as_uri() + "?mode=rw", uri=True)) as db, db:
            changed = db.execute("UPDATE tb_books SET last_read_position='', reading_percentage=0 "
                                 "WHERE title=?", (LOCAL_TITLE,)).rowcount
            require(changed == 1, "Missing synthetic EPUB")
        open_epub(install, tmp, root, LOCAL_TITLE, tmp, linger=linger)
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

    forwarded = Path(os.environ["RUNNER_TEMP"]) / "anx-install" / "forwarded.epub"
    make_epub(forwarded, "CI second launch")
    env = dict(os.environ, TMP=str(Path(os.environ["RUNNER_TEMP"]) / "anx-install" / "browser"),
               TEMP=str(Path(os.environ["RUNNER_TEMP"]) / "anx-install" / "browser"))
    env["WEBVIEW2_USER_DATA_FOLDER"] = str(Path(env["TMP"]) / "runner-override")
    second = subprocess.Popen([str(installed / "anx_reader.exe"), str(forwarded)],
                              cwd=installed, env=env)
    try:
        wait("second process forwarded its file and exited", lambda: second.poll() is not None, 20)
        require(second.returncode == 0, "Second launch did not hand off to the existing reader")
        require(sum(1 for item in psutil.process_iter(["name", "exe"])
                    if item.info["name"] and item.info["name"].lower() == "anx_reader.exe") == 1,
                "A second reader window remained open")
        ui.foreground()
        ui.element("Import 1 book")
        ui.click("Cancel")
        ui.element("There are no books.")
        require(forwarded.is_file(), "The original file was changed during handoff")
        print("PASS second process activated the existing reader and used local import confirmation",
              flush=True)
    finally:
        if second.poll() is None:
            second.kill()
            second.wait(timeout=10)
        forwarded.unlink(missing_ok=True)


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

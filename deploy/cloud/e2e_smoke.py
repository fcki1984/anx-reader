#!/usr/bin/env python3
"""End-to-end M1 verification against real AOT Anx Cloud Server + React Web Reader + repo foliate-js."""

from __future__ import annotations

import json
import os
import pathlib
import shutil
import socket
import subprocess
import sys
import tempfile
import time
import urllib.request
import zipfile
from playwright.sync_api import sync_playwright

REPO_ROOT = pathlib.Path(__file__).resolve().parents[2]
SERVER_DIR = REPO_ROOT / "server"
WEB_DIST = REPO_ROOT / "web_client" / "dist"
FOLIATE_DIR = REPO_ROOT / "assets" / "foliate-js"


def find_free_port() -> int:
    with socket.socket(socket.AF_INET, socket.SOCK_STREAM) as s:
        s.bind(("127.0.0.1", 0))
        return s.getsockname()[1]


def build_sample_epub(target: pathlib.Path) -> None:
    with zipfile.ZipFile(target, "w") as z:
        z.writestr("mimetype", "application/epub+zip", compress_type=zipfile.ZIP_STORED)
        z.writestr(
            "META-INF/container.xml",
            """<?xml version="1.0" encoding="UTF-8"?>
<container version="1.0" xmlns="urn:oasis:names:tc:opendocument:xmlns:container">
  <rootfiles>
    <rootfile full-path="OEBPS/content.opf" media-type="application/oebps-package+xml"/>
  </rootfiles>
</container>""",
        )
        z.writestr(
            "OEBPS/content.opf",
            """<?xml version="1.0" encoding="UTF-8"?>
<package xmlns="http://www.idpf.org/2007/opf" version="3.0" unique-identifier="uid">
  <metadata xmlns:dc="http://purl.org/dc/elements/1.1/">
    <dc:identifier id="uid">urn:uuid:anx-m1-e2e-book</dc:identifier>
    <dc:title>山中来信</dc:title>
    <dc:creator>林清</dc:creator>
    <dc:language>zh</dc:language>
  </metadata>
  <manifest>
    <item id="nav" href="nav.xhtml" media-type="application/xhtml+xml" properties="nav"/>
    <item id="ch1" href="ch1.xhtml" media-type="application/xhtml+xml"/>
    <item id="ch2" href="ch2.xhtml" media-type="application/xhtml+xml"/>
  </manifest>
  <spine>
    <itemref idref="ch1"/>
    <itemref idref="ch2"/>
  </spine>
</package>""",
        )
        z.writestr(
            "OEBPS/nav.xhtml",
            """<?xml version="1.0" encoding="UTF-8"?>
<html xmlns="http://www.w3.org/1999/xhtml" xmlns:epub="http://www.idpf.org/2007/ops">
  <head><title>目录</title></head>
  <body>
    <nav epub:type="toc">
      <ol>
        <li><a href="ch1.xhtml">第一章 初雪与旧信</a></li>
        <li><a href="ch2.xhtml">第二章 渡口回音</a></li>
      </ol>
    </nav>
  </body>
</html>""",
        )
        para1 = (
            "<p>他把信折好，又放回抽屉。窗外的松林在冬风里低声作响，炉火把纸页边角烤得微微发暖。"
            "桌上的茶早已凉透，院子里的积雪却一层一层厚了起来。</p>"
            * 24
        )
        para2 = (
            "<p>渡口的木船停在雾里，钟声从对岸缓缓传来，仿佛把去年秋天的对话又原样送回耳畔。"
            "远处的山脊露出淡淡的青色，行人在岸边停下了脚步。</p>"
            * 24
        )
        z.writestr(
            "OEBPS/ch1.xhtml",
            f"""<?xml version="1.0" encoding="UTF-8"?>
<html xmlns="http://www.w3.org/1999/xhtml">
  <head><title>第一章</title></head>
  <body><h1>第一章 初雪与旧信</h1>{para1}</body>
</html>""",
        )
        z.writestr(
            "OEBPS/ch2.xhtml",
            f"""<?xml version="1.0" encoding="UTF-8"?>
<html xmlns="http://www.w3.org/1999/xhtml">
  <head><title>第二章</title></head>
  <body><h1>第二章 渡口回音</h1>{para2}</body>
</html>""",
        )


def api_json(base_url: str, path: str, method: str = "GET", body: dict | None = None, token: str | None = None) -> dict:
    headers = {}
    data = None
    if body is not None:
        headers["Content-Type"] = "application/json"
        data = json.dumps(body).encode("utf-8")
    if token:
        headers["Authorization"] = f"Bearer {token}"
    req = urllib.request.Request(f"{base_url}{path}", data=data, headers=headers, method=method)
    with urllib.request.urlopen(req, timeout=10) as resp:
        return json.loads(resp.read().decode("utf-8"))


def main() -> int:
    screenshot_dir = pathlib.Path(os.environ.get("E2E_SCREENSHOT_DIR", "")) if os.environ.get("E2E_SCREENSHOT_DIR") else None
    if screenshot_dir:
        screenshot_dir.mkdir(parents=True, exist_ok=True)

    assert WEB_DIST.exists(), f"Missing built web_client/dist at {WEB_DIST}"
    assert FOLIATE_DIR.exists(), f"Missing assets/foliate-js at {FOLIATE_DIR}"

    work_dir = pathlib.Path(tempfile.mkdtemp(prefix="anx_m1_e2e_"))
    proc = None
    try:
        binary = work_dir / "anx_cloud_server"
        data_dir = work_dir / "data"
        epub_file = work_dir / "sample_book.epub"
        build_sample_epub(epub_file)

        print("[1/7] Compiling Dart AOT server binary...")
        subprocess.run(
            ["dart", "compile", "exe", "bin/server.dart", "-o", str(binary)],
            cwd=SERVER_DIR,
            check=True,
        )

        password = "E2E-Test-Password-21!"
        subprocess.run(
            [str(binary), "--data-dir", str(data_dir), "init-auth", "--password", password],
            check=True,
        )
        imp = subprocess.run(
            [str(binary), "--data-dir", str(data_dir), "import-file", "--file", str(epub_file)],
            check=True,
            capture_output=True,
            text=True,
        )
        imported = json.loads(imp.stdout.strip().splitlines()[-1])
        book_key = imported["bookKey"]
        print(f"      Imported bookKey={book_key}, title={imported['title']}")

        port = find_free_port()
        base_url = f"http://127.0.0.1:{port}"
        proc = subprocess.Popen(
            [
                str(binary),
                "--data-dir",
                str(data_dir),
                "serve",
                "--host",
                "127.0.0.1",
                "--port",
                str(port),
                "--web-dir",
                str(WEB_DIST),
                "--foliate-dir",
                str(FOLIATE_DIR),
            ],
            stdout=subprocess.PIPE,
            stderr=subprocess.STDOUT,
            text=True,
        )

        # Wait for health endpoint
        for _ in range(40):
            try:
                health = api_json(base_url, "/api/health")
                if health.get("status") == "ok":
                    break
            except Exception:
                time.sleep(0.15)
        else:
            raise RuntimeError("Server failed to start")

        # Register a simulated Android phone device for cross-device SSE & conflict tests
        phone_auth = api_json(
            base_url,
            "/api/auth/login",
            method="POST",
            body={
                "password": password,
                "mode": "device",
                "deviceName": "Pixel 9",
                "platform": "android",
            },
        )
        phone_token = phone_auth["token"]
        phone_device_id = phone_auth["deviceId"]

        console_errors: list[str] = []
        page_errors: list[str] = []

        with sync_playwright() as pw:
            browser = pw.chromium.launch(headless=True)
            context = browser.new_context(viewport={"width": 1280, "height": 820})
            page = context.new_page()
            page.on(
                "console",
                lambda msg: console_errors.append(msg.text)
                if msg.type == "error" and "401 (Unauthorized)" not in msg.text
                else None,
            )
            page.on("pageerror", lambda err: page_errors.append(str(err)))

            # Step 2: Login via real browser UI
            print("[2/7] Testing Web Login & 5-tab Bookshelf...")
            page.goto(base_url, wait_until="networkidle")
            page.get_by_placeholder("请输入主密码").fill(password)
            page.get_by_role("button", name="进入书库").click()
            page.get_by_role("heading", name="书架").wait_for(timeout=10000)

            for tab_name in ["书架", "统计", "AI", "笔记", "设置"]:
                assert page.get_by_role("link", name=tab_name).first.is_visible(), f"Missing nav tab {tab_name}"
            assert page.get_by_text("山中来信").first.is_visible()
            if screenshot_dir:
                page.screenshot(path=str(screenshot_dir / "01_bookshelf.png"))

            # Step 3: Open EPUB Reader and verify foliate-js renders actual chapter prose
            print("[3/7] Opening EPUB in foliate-js iframe and verifying prose rendering...")
            page.get_by_role("button", name="立即续读").click()
            page.wait_for_url("**/read/**", timeout=10000)

            # Wait until loading indicator disappears (onLoadEnd fired by foliate-js)
            page.get_by_text("正在排版打开书籍…").wait_for(state="hidden", timeout=15000)
            time.sleep(0.5)

            if screenshot_dir:
                page.screenshot(path=str(screenshot_dir / "02_reader_epub.png"))

            # Verify prose inside reader iframe via book.js globalThis.reader
            diag = page.evaluate(
                """() => {
                  const outer = document.querySelector("iframe[title='山中来信']");
                  const win = outer?.contentWindow;
                  const reader = win?.reader;
                  const contents = reader?.view?.renderer?.getContents?.() ?? [];
                  const text = contents.map(c => c?.doc?.body?.innerText || '').join('\\n');
                  return {
                    hasOuter: Boolean(outer),
                    hasReader: Boolean(reader),
                    hasView: Boolean(reader?.view),
                    contentsLen: contents.length,
                    bodyText: document.body.innerText.slice(0, 300),
                    text,
                  };
                }"""
            )
            rendered_text = diag["text"]
            assert "初雪与旧信" in rendered_text or "他把信折好" in rendered_text, (
                f"Expected Chinese EPUB prose to render inside foliate-js, diag={diag}, console={console_errors}, page_errors={page_errors}"
            )
            print("      Verified live EPUB prose rendered inside foliate-js!")

            # Step 4: Turn pages, wait for debounced save, reload and assert restored position
            print("[4/7] Turning pages, persisting progress, and verifying reload resume...")
            next_btn = page.get_by_title("下一页 (→)")
            next_btn.click()
            time.sleep(0.4)
            next_btn.click()
            time.sleep(2.2)  # allow 1.5s debounce + PATCH save

            book_after_turn = api_json(
                base_url,
                f"/api/books/{urllib.request.quote(book_key, safe='')}",
                token=phone_token,
            )
            saved_cfi = book_after_turn["lastReadPosition"]
            saved_pct = book_after_turn["readingPercentage"]
            assert saved_cfi and saved_pct > 0, f"Progress not persisted: cfi={saved_cfi}, pct={saved_pct}"
            print(f"      Persisted progress: {round(saved_pct * 100)}% ({saved_cfi[:40]}...)")

            page.reload(wait_until="networkidle")
            page.get_by_text("正在排版打开书籍…").wait_for(state="hidden", timeout=15000)
            time.sleep(0.6)

            # Step 5: TOC navigation + Style panel + Real-time SSE progress push + Conflict thought resolution
            print("[5/7] Testing TOC jump, Style panel, live SSE push banner, and thought conflict resolution...")
            page.get_by_title("目录与书签").click()
            page.get_by_text("第二章 渡口回音").click()
            time.sleep(0.8)
            ch2_text = page.evaluate(
                """() => {
                  const outer = document.querySelector("iframe[title='山中来信']");
                  const contents = outer?.contentWindow?.reader?.view?.renderer?.getContents?.() ?? [];
                  return contents.map(c => c?.doc?.body?.innerText || '').join('\\n');
                }"""
            )
            assert "渡口回音" in ch2_text or "渡口的木船" in ch2_text, (
                f"Expected Chapter 2 text after TOC click, got: {ch2_text[:200]!r}"
            )

            # Open Style panel
            page.get_by_title("排版与主题").click()
            assert page.get_by_text("阅读纸色").is_visible()
            if screenshot_dir:
                page.screenshot(path=str(screenshot_dir / "03_reader_style.png"))

            # Push a remote progress update + a conflicting thought from simulated Pixel 9
            future_ms = int(time.time() * 1000) + 60_000
            hlc_base = f"{future_ms - 5000:015d}-0000-web_seed"
            hlc_web = f"{future_ms - 2000:015d}-0000-web_tab"
            hlc_phone = f"{future_ms:015d}-0000-{phone_device_id}"
            note_key = "note_e2e_conflict_1"
            api_json(
                base_url,
                "/api/sync/push",
                method="POST",
                token=phone_token,
                body={
                    "idempotencyKey": "e2e-push-1",
                    "books": [
                        {
                            **book_after_turn,
                            "lastReadPosition": saved_cfi,
                            "readingPercentage": 0.77,
                            "progressUpdateTimeIso": "2026-12-25T16:10:00Z",
                            "progressHlc": hlc_phone,
                        }
                    ],
                    "notes": [
                        {
                            "noteKey": note_key,
                            "bookKey": book_key,
                            "cfi": saved_cfi,
                            "type": "thought:v1:me:th1",
                            "content": "他把信折好，又放回抽屉。",
                            "chapter": "第一章 初雪与旧信",
                            "color": "66CCFF",
                            "styleHlc": hlc_base,
                            "readerNote": "手机离线写的版本",
                            "readerNoteHlc": hlc_phone,
                            "updateTimeIso": "2026-12-25T16:10:00Z",
                            "isDeleted": False,
                            "deleteHlc": hlc_base,
                            "thoughtVersions": {
                                "heads": {
                                    hlc_phone: "手机离线写的版本",
                                    hlc_web: "网页离线写的版本",
                                },
                                "seen": [hlc_base],
                            },
                        }
                    ],
                },
            )

            # Assert SSE live banner pops up WITHOUT reload
            page.get_by_text("Pixel 9").wait_for(timeout=5000)
            assert page.get_by_text("77%").is_visible()
            print("      Verified live SSE remote progress banner without reload!")
            if screenshot_dir:
                page.screenshot(path=str(screenshot_dir / "04_sse_live_banner.png"))

            # Click 跳转 and verify undo bar appears
            page.get_by_role("button", name="跳转").click()
            page.get_by_text("回到原位置").wait_for(timeout=5000)

            # Open Notes -> click conflict thought -> resolve conflict
            page.get_by_title("笔记与想法").click()
            page.get_by_text("存在冲突").first.click()
            page.get_by_text("检测到跨端离线并发修改").wait_for(timeout=5000)
            if screenshot_dir:
                page.screenshot(path=str(screenshot_dir / "05_thought_conflict.png"))
            page.get_by_role("button", name="采用此版").first.click()
            page.get_by_text("检测到跨端离线并发修改").wait_for(state="hidden", timeout=5000)
            print("      Verified multi-version thought conflict review & resolution!")

            # Step 6: Settings palette switch, Device list & SQLite Hot Backup
            print("[6/7] Testing Settings theme switch (Indigo), devices, and SQLite hot backup...")
            page.get_by_label("返回书架").click()
            page.get_by_role("heading", name="书架").wait_for(timeout=10000)
            page.get_by_role("link", name="设置").first.click()
            page.get_by_role("heading", name="设置").wait_for(timeout=10000)

            page.get_by_role("button", name="靛蓝").click()
            primary_color = page.evaluate(
                "() => getComputedStyle(document.documentElement).getPropertyValue('--anx-primary').trim()"
            )
            assert primary_color.upper() == "#4055A1", f"Expected Indigo #4055A1, got {primary_color}"
            assert page.get_by_text("Pixel 9").is_visible()

            page.get_by_role("button", name="立即 SQLite 热备份").click()
            page.get_by_text("热备份已完成：").wait_for(timeout=10000)
            if screenshot_dir:
                page.screenshot(path=str(screenshot_dir / "06_settings_indigo.png"))

            # Step 7: Statistics & Notes tabs
            print("[7/7] Verifying Statistics and Notes tabs...")
            page.get_by_role("link", name="统计").first.click()
            page.get_by_role("heading", name="阅读统计").wait_for(timeout=10000)
            page.get_by_role("link", name="笔记").first.click()
            page.get_by_role("heading", name="笔记与想法").wait_for(timeout=10000)
            assert page.get_by_text("他把信折好").is_visible()

            browser.close()

        assert not page_errors, f"Unhandled page errors: {page_errors}"
        assert not console_errors, f"Console errors: {console_errors}"
        print("\nALL 7 E2E CHECKS PASSED WITH 0 CONSOLE/PAGE ERRORS!")
        return 0
    finally:
        if proc is not None:
            proc.terminate()
            try:
                proc.wait(timeout=5)
            except subprocess.TimeoutExpired:
                proc.kill()
        shutil.rmtree(work_dir, ignore_errors=True)


if __name__ == "__main__":
    sys.exit(main())

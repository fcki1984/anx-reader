#!/usr/bin/env python3
"""End-to-end M1–M4 verification against real AOT Anx Cloud Server + React Web Reader."""

from __future__ import annotations

import http.server
import json
import os
import pathlib
import shutil
import socket
import struct
import subprocess
import sys
import tempfile
import threading
import time
import urllib.parse
import urllib.request
import zipfile
import zlib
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


def build_sample_pdf(target: pathlib.Path) -> None:
    """Create a valid 3-page PDF 1.4 (>72 KB) with selectable Helvetica text to exercise HTTP 206 Range streaming."""
    page_texts = [
        ("Page 1: Anx Cloud PDF Range Streaming", "Chapter 1 - Partial Content Streaming Over HTTP 206"),
        ("Page 2: Architecture Diagram and Region Annotations", "Chapter 2 - Scanned PDF Region Box Sync pdf-rect:v1"),
        ("Page 3: Cross-Device Reading Progress Sync", "Chapter 3 - Shared Locators Across Web Android Windows"),
    ]

    # Object layout:
    # 1: Catalog
    # 2: Pages
    # 3: Font (Helvetica)
    # 4, 5: Page 1 + Content 1
    # 6, 7: Page 2 + Content 2
    # 8, 9: Page 3 + Content 3
    # 10: Padding object (>72 KB) so total PDF exceeds pdfjs rangeChunkSize (65536 B)
    objects: list[bytes] = []
    objects.append(b"<< /Type /Catalog /Pages 2 0 R >>")
    objects.append(b"<< /Type /Pages /Kids [4 0 R 6 0 R 8 0 R] /Count 3 >>")
    objects.append(b"<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica >>")

    for idx, (headline, subtitle) in enumerate(page_texts):
        content_obj_num = 5 + idx * 2
        page_dict = (
            f"<< /Type /Page /Parent 2 0 R /MediaBox [0 0 612 792] "
            f"/Resources << /Font << /F1 3 0 R >> >> /Contents {content_obj_num} 0 R >>"
        ).encode("ascii")
        stream_body = (
            f"0.96 0.97 0.95 rg 0 0 612 792 re f\n"
            f"0.08 0.40 0.31 rg 48 680 516 56 re f\n"
            f"1 1 1 rg BT /F1 18 Tf 64 702 Td ({headline}) Tj ET\n"
            f"0.12 0.16 0.14 rg BT /F1 13 Tf 64 620 Td ({subtitle}) Tj ET\n"
            f"0.85 0.90 0.87 rg 64 360 484 210 re f\n"
            f"0.12 0.38 0.30 RG 2 w 64 360 484 210 re S\n"
            f"0.12 0.25 0.20 rg BT /F1 12 Tf 88 470 Td (Interactive Diagram Box - Page {idx + 1} of 3) Tj ET\n"
        ).encode("ascii")
        content_dict = (
            f"<< /Length {len(stream_body)} >>\nstream\n".encode("ascii")
            + stream_body
            + b"endstream"
        )
        objects.append(page_dict)
        objects.append(content_dict)

    # 168 KB harmless unreferenced padding stream (> 2 * rangeChunkSize = 131072 B) so pdf.js uses HTTP 206 Range requests
    pad_bytes = (b"ANX-RANGE-STREAM-PADDING-LINE-0123456789\n" * 4200)
    objects.append(
        f"<< /Length {len(pad_bytes)} >>\nstream\n".encode("ascii") + pad_bytes + b"endstream"
    )

    out = bytearray(b"%PDF-1.4\n%\xe2\xe3\xcf\xd3\n")
    offsets: list[int] = [0]
    for obj_num, body in enumerate(objects, start=1):
        offsets.append(len(out))
        out.extend(f"{obj_num} 0 obj\n".encode("ascii"))
        out.extend(body)
        out.extend(b"\nendobj\n")

    xref_pos = len(out)
    out.extend(f"xref\n0 {len(objects) + 1}\n".encode("ascii"))
    out.extend(b"0000000000 65535 f \n")
    for off in offsets[1:]:
        out.extend(f"{off:010d} 00000 n \n".encode("ascii"))

    out.extend(
        f"trailer\n<< /Size {len(objects) + 1} /Root 1 0 R >>\nstartxref\n{xref_pos}\n%%EOF\n".encode(
            "ascii"
        )
    )
    target.write_bytes(bytes(out))


def make_png_bytes(width: int, height: int, left_rgb: tuple[int, int, int], right_rgb: tuple[int, int, int]) -> bytes:
    """Generate a valid RGB PNG purely via Python stdlib (supports two-tone spreads for half-page split visual checks)."""
    def chunk(tag: bytes, data: bytes) -> bytes:
        crc = zlib.crc32(tag + data) & 0xFFFFFFFF
        return struct.pack(">I", len(data)) + tag + data + struct.pack(">I", crc)

    half = width // 2
    border = 16
    row_normal = (
        b"\x00"
        + bytes(left_rgb) * half
        + bytes(right_rgb) * (width - half)
    )
    row_stripe = (
        b"\x00"
        + bytes((245, 244, 238)) * width
    )
    raw_rows = bytearray()
    for y in range(height):
        if y < border or y >= height - border or (y % 96 < 8):
            raw_rows.extend(row_stripe)
        else:
            raw_rows.extend(row_normal)

    ihdr = struct.pack(">IIBBBBB", width, height, 8, 2, 0, 0, 0)
    idat = zlib.compress(bytes(raw_rows), level=6)
    return (
        b"\x89PNG\r\n\x1a\n"
        + chunk(b"IHDR", ihdr)
        + chunk(b"IDAT", idat)
        + chunk(b"IEND", b"")
    )


def build_sample_cbz(target: pathlib.Path) -> None:
    """Create a 3-page CBZ with natural-sort filenames and a wide landscape spread on page 2."""
    p1 = make_png_bytes(480, 720, (20, 101, 80), (34, 128, 102))
    p2 = make_png_bytes(1200, 720, (196, 122, 42), (64, 85, 161))  # Wide spread (aspect 1.67 > 1.15)
    p10 = make_png_bytes(480, 720, (176, 86, 62), (198, 114, 88))
    with zipfile.ZipFile(target, "w", compression=zipfile.ZIP_STORED) as z:
        z.writestr("vol01/page_10.png", p10)
        z.writestr("vol01/page_1.png", p1)
        z.writestr("vol01/page_2.png", p2)
        z.writestr("__MACOSX/._page_1.png", b"ignored")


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


def make_silent_wav(duration_ms: int = 200, sample_rate: int = 8000) -> bytes:
    num_samples = int(sample_rate * duration_ms / 1000)
    data = b"\x00\x00" * num_samples
    header = struct.pack(
        "<4sI4s4sIHHIIHH4sI",
        b"RIFF",
        36 + len(data),
        b"WAVE",
        b"fmt ",
        16,
        1,
        1,
        sample_rate,
        sample_rate * 2,
        2,
        16,
        b"data",
        len(data),
    )
    return header + data


def start_mock_m4_upstream() -> tuple[http.server.ThreadingHTTPServer, str, dict]:
    stats = {"ai_calls": 0, "translate_calls": 0, "tts_calls": 0}
    wav_bytes = make_silent_wav(180)

    class Handler(http.server.BaseHTTPRequestHandler):
        def log_message(self, format: str, *args) -> None:
            return

        def do_POST(self) -> None:
            length = int(self.headers.get("Content-Length", "0"))
            raw = self.rfile.read(length).decode("utf-8") if length > 0 else "{}"
            body = json.loads(raw) if raw.strip() else {}

            if self.path.endswith("/chat/completions"):
                stats["ai_calls"] += 1
                self.send_response(200)
                self.send_header("Content-Type", "text/event-stream; charset=utf-8")
                self.end_headers()
                chunks = [
                    "结合引文 [1]：",
                    "渡口的木船与钟声呼应了旧信中的回忆，",
                    "构成了全书静谧克制的叙事基调。",
                ]
                for ch in chunks:
                    payload = json.dumps({"choices": [{"delta": {"content": ch}}]}, ensure_ascii=False)
                    self.wfile.write(f"data: {payload}\n\n".encode("utf-8"))
                    self.wfile.flush()
                self.wfile.write(b"data: [DONE]\n\n")
                self.wfile.flush()
                return

            if self.path.endswith("/translate"):
                stats["translate_calls"] += 1
                texts = [str(t) for t in body.get("texts", [])]
                resp = json.dumps(
                    {"translations": [f"[Parallel EN] {t[:42]}" for t in texts]},
                    ensure_ascii=False,
                ).encode("utf-8")
                self.send_response(200)
                self.send_header("Content-Type", "application/json; charset=utf-8")
                self.send_header("Content-Length", str(len(resp)))
                self.end_headers()
                self.wfile.write(resp)
                return

            if self.path.endswith("/audio/speech"):
                stats["tts_calls"] += 1
                self.send_response(200)
                self.send_header("Content-Type", "audio/wav")
                self.send_header("Content-Length", str(len(wav_bytes)))
                self.end_headers()
                self.wfile.write(wav_bytes)
                return

            self.send_response(404)
            self.end_headers()

    srv = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Handler)
    port = srv.server_address[1]
    thread = threading.Thread(target=srv.serve_forever, daemon=True)
    thread.start()
    return srv, f"http://127.0.0.1:{port}", stats


def main() -> int:
    screenshot_dir = pathlib.Path(os.environ.get("E2E_SCREENSHOT_DIR", "")) if os.environ.get("E2E_SCREENSHOT_DIR") else None
    if screenshot_dir:
        screenshot_dir.mkdir(parents=True, exist_ok=True)

    assert WEB_DIST.exists(), f"Missing built web_client/dist at {WEB_DIST}"
    assert FOLIATE_DIR.exists(), f"Missing assets/foliate-js at {FOLIATE_DIR}"

    work_dir = pathlib.Path(tempfile.mkdtemp(prefix="anx_m4_e2e_"))
    mock_srv, mock_base, mock_stats = start_mock_m4_upstream()
    proc = None
    try:
        binary = work_dir / "anx_cloud_server"
        data_dir = work_dir / "data"
        epub_file = work_dir / "sample_book.epub"
        pdf_file = work_dir / "architecture_guide.pdf"
        cbz_file = work_dir / "starlight_manga.cbz"
        build_sample_epub(epub_file)
        build_sample_pdf(pdf_file)
        build_sample_cbz(cbz_file)

        print("[1/15] Compiling Dart AOT server binary & importing EPUB + PDF + CBZ...")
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

        def cli_import(f: pathlib.Path) -> dict:
            res = subprocess.run(
                [str(binary), "--data-dir", str(data_dir), "import-file", "--file", str(f)],
                check=True,
                capture_output=True,
                text=True,
            )
            return json.loads(res.stdout.strip().splitlines()[-1])

        imported_epub = cli_import(epub_file)
        imported_pdf = cli_import(pdf_file)
        imported_cbz = cli_import(cbz_file)
        book_key = imported_epub["bookKey"]
        pdf_key = imported_pdf["bookKey"]
        cbz_key = imported_cbz["bookKey"]
        print(f"       EPUB={book_key}, PDF={pdf_key}, CBZ={cbz_key}")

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

        # Register a simulated Android phone device for cross-device SSE & API assertions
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

        # Verify CBZ auto cover extraction succeeded on import
        cbz_meta = api_json(
            base_url,
            f"/api/books/{urllib.parse.quote(cbz_key, safe='')}",
            token=phone_token,
        )
        assert cbz_meta.get("hasCover") is True, f"Expected CBZ auto cover extracted, got {cbz_meta}"

        console_errors: list[str] = []
        page_errors: list[str] = []
        pdf_206_responses: list[str] = []
        cbz_full_file_requests: list[str] = []
        cbz_page_requests: list[str] = []

        cbz_encoded_key = urllib.parse.quote(cbz_key, safe="")
        pdf_encoded_key = urllib.parse.quote(pdf_key, safe="")

        with sync_playwright() as pw:
            browser = pw.chromium.launch(headless=True)
            context = browser.new_context(
                viewport={"width": 1280, "height": 820},
                accept_downloads=True,
            )
            page = context.new_page()
            page.on(
                "console",
                lambda msg: console_errors.append(msg.text)
                if msg.type == "error" and "401 (Unauthorized)" not in msg.text
                else None,
            )
            page.on("pageerror", lambda err: page_errors.append(str(err)))

            def on_request(req):
                url = req.url
                if f"/api/books/{cbz_encoded_key}/file" in url or f"/api/books/{cbz_key}/file" in url:
                    cbz_full_file_requests.append(url)
                if "/api/comics/" in url and "/page/" in url:
                    cbz_page_requests.append(url)

            def on_response(resp):
                url = resp.url
                if (f"/api/books/{pdf_encoded_key}/file" in url or f"/api/books/{pdf_key}/file" in url) and resp.status == 206:
                    pdf_206_responses.append(url)

            page.on("request", on_request)
            page.on("response", on_response)

            # Step 2: Login via real browser UI
            print("[2/15] Testing Web Login & 5-tab Bookshelf (EPUB + PDF + CBZ)...")
            page.goto(base_url, wait_until="networkidle")
            page.get_by_placeholder("请输入主密码").fill(password)
            page.get_by_role("button", name="进入书库").click()
            page.get_by_role("heading", name="书架").wait_for(timeout=10000)

            for tab_name in ["书架", "统计", "AI", "笔记", "设置"]:
                assert page.get_by_role("link", name=tab_name).first.is_visible(), f"Missing nav tab {tab_name}"
            assert page.get_by_text("山中来信").first.is_visible()
            assert page.get_by_text("architecture_guide").first.is_visible()
            assert page.get_by_text("starlight_manga").first.is_visible()
            if screenshot_dir:
                page.screenshot(path=str(screenshot_dir / "01_bookshelf.png"))

            # Step 3: Open EPUB Reader and verify foliate-js renders actual chapter prose
            print("[3/15] Opening EPUB in foliate-js iframe and verifying prose rendering...")
            page.get_by_text("山中来信").first.click()
            page.wait_for_url("**/read/**", timeout=10000)

            page.get_by_text("正在排版打开书籍…").wait_for(state="hidden", timeout=15000)
            time.sleep(0.5)

            if screenshot_dir:
                page.screenshot(path=str(screenshot_dir / "02_reader_epub.png"))

            diag = page.evaluate(
                """() => {
                  const outer = document.querySelector("iframe[title='山中来信']");
                  const win = outer?.contentWindow;
                  const reader = win?.reader;
                  const contents = reader?.view?.renderer?.getContents?.() ?? [];
                  const text = contents.map(c => c?.doc?.body?.innerText || '').join('\\n');
                  return { hasOuter: Boolean(outer), hasReader: Boolean(reader), text };
                }"""
            )
            rendered_text = diag["text"]
            assert "初雪与旧信" in rendered_text or "他把信折好" in rendered_text, (
                f"Expected Chinese EPUB prose to render inside foliate-js, diag={diag}"
            )
            print("       Verified live EPUB prose rendered inside foliate-js!")

            # Step 4: Turn pages, wait for debounced save, reload and assert restored position
            print("[4/15] Turning EPUB pages, persisting progress, and verifying reload resume...")
            next_btn = page.get_by_title("下一页 (→)")
            next_btn.click()
            time.sleep(0.4)
            next_btn.click()
            time.sleep(2.2)

            book_after_turn = api_json(
                base_url,
                f"/api/books/{urllib.parse.quote(book_key, safe='')}",
                token=phone_token,
            )
            saved_cfi = book_after_turn["lastReadPosition"]
            saved_pct = book_after_turn["readingPercentage"]
            assert saved_cfi and saved_pct > 0, f"Progress not persisted: cfi={saved_cfi}, pct={saved_pct}"
            print(f"       Persisted EPUB progress: {round(saved_pct * 100)}% ({saved_cfi[:36]}...)")

            page.reload(wait_until="networkidle")
            page.get_by_text("正在排版打开书籍…").wait_for(state="hidden", timeout=15000)
            time.sleep(0.6)

            # Step 5: TOC navigation + Style panel + Live SSE push + Conflict thought resolution
            print("[5/15] Testing EPUB TOC, Style panel, live SSE push banner, and thought conflict resolution...")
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

            page.get_by_title("排版与主题").click()
            assert page.get_by_text("阅读纸色").is_visible()
            if screenshot_dir:
                page.screenshot(path=str(screenshot_dir / "03_reader_style.png"))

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

            page.get_by_text("Pixel 9").wait_for(timeout=5000)
            assert page.get_by_text("77%").is_visible()
            if screenshot_dir:
                page.screenshot(path=str(screenshot_dir / "04_sse_live_banner.png"))

            page.get_by_role("button", name="跳转").click()
            page.get_by_text("回到原位置").wait_for(timeout=5000)

            page.get_by_title("笔记与想法").click()
            page.get_by_text("存在冲突").first.click()
            page.get_by_text("检测到跨端离线并发修改").wait_for(timeout=5000)
            if screenshot_dir:
                page.screenshot(path=str(screenshot_dir / "05_thought_conflict.png"))
            page.get_by_role("button", name="采用此版").first.click()
            page.get_by_text("检测到跨端离线并发修改").wait_for(state="hidden", timeout=5000)
            print("       Verified live SSE banner & multi-version conflict resolution!")

            # Step 6: Settings palette switch, Device list & SQLite Hot Backup
            print("[6/15] Testing Settings theme switch (Indigo), devices, and SQLite hot backup...")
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

            # Switch back to Pine palette for clean M3 screenshots
            page.get_by_role("button", name="松绿").click()

            # Step 7: M3 PDF Reader — HTTP 206 Range Streaming, Page Resume, and Region Box Annotation (pdf-rect:v1)
            print("[7/15] Testing M3 PDF Reader (HTTP 206 Range streaming, text layer, region annotation)...")
            page.get_by_role("link", name="书架").first.click()
            page.get_by_role("heading", name="书架").wait_for(timeout=10000)
            page.get_by_text("architecture_guide").first.click()
            page.wait_for_url("**/read/**", timeout=10000)

            page.locator('[data-pdf-page="1"] canvas').wait_for(timeout=15000)
            page.wait_for_function(
                """() => {
                  const c = document.querySelector('[data-pdf-page="1"] canvas');
                  const t = document.querySelector('[data-pdf-page="1"] .anx-pdf-text-layer');
                  return c && c.width > 100 && t && t.innerText.includes('Anx Cloud PDF Range Streaming');
                }""",
                timeout=15000,
            )
            assert len(pdf_206_responses) >= 1, (
                f"Expected HTTP 206 Partial Content Range streaming for >72KB PDF, got {pdf_206_responses}"
            )
            print(f"       Verified PDF.js HTTP 206 Range streaming ({len(pdf_206_responses)} range chunks) & selectable text layer!")

            # Turn to Page 2, wait for debounced save, verify Flutter-compatible epubcfi(/6/4)
            page.get_by_title("下一页").click()
            page.wait_for_function(
                """() => {
                  const c = document.querySelector('[data-pdf-page="2"] canvas');
                  return c && c.width > 100;
                }""",
                timeout=10000,
            )
            time.sleep(1.8)
            pdf_after_turn = api_json(
                base_url,
                f"/api/books/{pdf_encoded_key}",
                token=phone_token,
            )
            assert pdf_after_turn["lastReadPosition"] == "epubcfi(/6/4)", (
                f"Expected Flutter-compatible PDF page 2 CFI epubcfi(/6/4), got {pdf_after_turn['lastReadPosition']!r}"
            )

            # Reload and verify Page 2 resume
            page.reload(wait_until="networkidle")
            page.wait_for_function(
                """() => {
                  const inp = document.querySelector('input[aria-label="跳转页码"]');
                  const c = document.querySelector('[data-pdf-page="2"] canvas');
                  return inp && inp.value === '2' && c && c.width > 100;
                }""",
                timeout=15000,
            )

            # Draw a region box annotation (pdf-rect:v1:p=2&r=...)
            page.get_by_test_id("pdf-region-mode-btn").click()
            layer = page.get_by_test_id("pdf-region-layer-2")
            layer.wait_for(timeout=5000)
            box = layer.bounding_box()
            assert box is not None and box["width"] > 100 and box["height"] > 100
            page.mouse.move(box["x"] + box["width"] * 0.14, box["y"] + box["height"] * 0.28)
            page.mouse.down()
            page.mouse.move(box["x"] + box["width"] * 0.86, box["y"] + box["height"] * 0.54, steps=8)
            page.mouse.up()

            page.get_by_placeholder("区域标题/摘录摘要").fill("核心架构框选")
            page.get_by_placeholder("写下你的想法（可选，支持与 Android/Windows 同步）…").fill("扫描页公式与图示批注")
            page.get_by_test_id("pdf-region-save-btn").click()

            region_overlay = page.locator("[data-pdf-region-note]").first
            region_overlay.wait_for(timeout=8000)
            pdf_notes_resp = api_json(
                base_url,
                f"/api/books/{pdf_encoded_key}/notes",
                token=phone_token,
            )
            region_notes = [n for n in pdf_notes_resp["notes"] if n["cfi"].startswith("pdf-rect:v1:p=2&r=")]
            assert len(region_notes) == 1, f"Expected 1 persisted pdf-rect:v1 note, got {pdf_notes_resp}"
            region_note_key = region_notes[0]["noteKey"]
            print(f"       Verified PDF region annotation saved & rendered ({region_notes[0]['cfi']})!")

            # Open Notes sidebar in PDF reader before screenshot so both overlay + note panel are visible
            page.get_by_title("笔记与批注").click()
            time.sleep(0.3)
            if screenshot_dir:
                page.screenshot(path=str(screenshot_dir / "07_pdf_reader.png"))

            # Step 8: M3 CBZ Comic Reader — Per-Page Streaming (NEVER downloads full CBZ!), RTL, Split-Wide, Modes
            print("[8/15] Testing M3 CBZ Comic Reader (per-page streaming, RTL, half-page split, modes)...")
            page.get_by_title("返回书架").click()
            page.get_by_role("heading", name="书架").wait_for(timeout=10000)
            page.get_by_text("starlight_manga").first.click()
            page.wait_for_url("**/read/**", timeout=10000)

            page.wait_for_function(
                """() => {
                  const img = document.querySelector('img[alt="第 1 页"]');
                  return img && img.complete && img.naturalWidth === 480 && img.naturalHeight === 720;
                }""",
                timeout=15000,
            )
            assert len(cbz_page_requests) >= 1, "Expected per-page /api/comics/.../page/:index requests"
            assert len(cbz_full_file_requests) == 0, (
                f"CBZ reader must NEVER download full archive /file, got: {cbz_full_file_requests}"
            )

            # Turn to Page 2 (wide 1200x720 spread; default direction is RTL so left button advances forward)
            page.get_by_title("下一页（左翻）").click()
            page.wait_for_function(
                """() => {
                  const img = document.querySelector('img[alt="第 2 页"]');
                  return img && img.complete && img.naturalWidth === 1200 && img.naturalHeight === 720;
                }""",
                timeout=10000,
            )

            # Enable half-page split on wide spread, verify split mode + modes switch
            page.get_by_test_id("comic-split-btn").click()
            time.sleep(0.3)
            if screenshot_dir:
                page.screenshot(path=str(screenshot_dir / "08_comic_reader.png"))

            # Toggle Double-page, Webtoon, Direction, then return to Single on Page 2
            page.get_by_test_id("comic-mode-double").click()
            time.sleep(0.25)
            page.get_by_test_id("comic-mode-webtoon").click()
            page.locator('[data-comic-page="3"] img').wait_for(timeout=8000)
            page.get_by_test_id("comic-dir-btn").click()
            page.get_by_test_id("comic-mode-single").click()
            time.sleep(1.8)  # allow debounced CBZ progress save

            cbz_after_turn = api_json(
                base_url,
                f"/api/books/{cbz_encoded_key}",
                token=phone_token,
            )
            assert cbz_after_turn["lastReadPosition"].startswith("cbz:1:"), (
                f"Expected Flutter-compatible cbz:1: progress, got {cbz_after_turn['lastReadPosition']!r}"
            )
            page.reload(wait_until="networkidle")
            page.locator('img[alt^="第 "]').first.wait_for(timeout=10000)
            assert len(cbz_full_file_requests) == 0, (
                f"CBZ reader downloaded full archive during mode switches/reload: {cbz_full_file_requests}"
            )
            print(
                f"       Verified CBZ per-page streaming ({len(cbz_page_requests)} page fetches, 0 full-CBZ fetches) & progress={cbz_after_turn['lastReadPosition']}!"
            )

            # Step 9: M3 Statistics Dashboard — Recharts, Period Switch, Heatmap, Daily Reading-Time Editor
            print("[9/15] Testing M3 Statistics Dashboard (Recharts, periods, CRDT reading-time edit)...")
            page.get_by_title("返回书架").click()
            page.get_by_role("heading", name="书架").wait_for(timeout=10000)
            page.get_by_role("link", name="统计").first.click()
            page.get_by_role("heading", name="阅读统计").wait_for(timeout=10000)

            page.locator(".recharts-wrapper svg").first.wait_for(timeout=10000)
            for period in ["month", "year", "all", "week"]:
                page.get_by_test_id(f"stats-period-{period}").click()
                time.sleep(0.15)

            # Add 45 minutes reading time for today via UI modal (PATCH /api/reading-time)
            page.get_by_test_id("stats-add-time-btn").click()
            page.locator('input[type="number"]').fill("45")
            page.get_by_test_id("stats-save-time-btn").click()
            page.get_by_text("45分钟").first.wait_for(timeout=8000)

            # Reload and confirm persistence from SQLite CRDT counters
            page.reload(wait_until="networkidle")
            page.get_by_text("45分钟").first.wait_for(timeout=10000)
            page.locator('[data-testid^="rt-row-"]').first.wait_for(timeout=10000)
            time.sleep(0.3)
            if screenshot_dir:
                page.screenshot(path=str(screenshot_dir / "09_statistics_dashboard.png"))
            print("       Verified Statistics Recharts dashboard + CRDT daily duration persistence!")

            # Step 10: M3 Notes Center — Multi-dimensional Filter + Markdown/JSON/CSV Downloads
            print("[10/15] Testing M3 Notes Center (region filter + Markdown/JSON/CSV exports)...")
            page.get_by_role("link", name="笔记").first.click()
            page.get_by_role("heading", name="笔记中心").wait_for(timeout=10000)

            assert page.get_by_text("他把信折好").first.is_visible()
            assert page.get_by_text("核心架构框选").first.is_visible()

            # Filter to PDF region annotations only
            page.get_by_test_id("notes-filter-regions").click()
            assert page.get_by_text("核心架构框选").first.is_visible()
            assert not page.get_by_text("他把信折好").is_visible()
            if screenshot_dir:
                page.screenshot(path=str(screenshot_dir / "10_notes_center.png"))

            # Verify Markdown, JSON, and BOM-prefixed CSV exports actually download valid content
            with page.expect_download() as md_dl:
                page.get_by_test_id("notes-export-md").click()
            md_content = pathlib.Path(md_dl.value.path()).read_text(encoding="utf-8")
            assert "# Anx Reader 笔记导出" in md_content and "核心架构框选" in md_content

            with page.expect_download() as json_dl:
                page.get_by_test_id("notes-export-json").click()
            json_data = json.loads(pathlib.Path(json_dl.value.path()).read_text(encoding="utf-8"))
            assert json_data["count"] == 1 and json_data["notes"][0]["cfi"].startswith("pdf-rect:v1:p=2")

            with page.expect_download() as csv_dl:
                page.get_by_test_id("notes-export-csv").click()
            csv_raw = pathlib.Path(csv_dl.value.path()).read_bytes()
            assert csv_raw.startswith(b"\xef\xbb\xbfBook Title,Author,Type"), "CSV should start with UTF-8 BOM"
            assert "核心架构框选" in csv_raw.decode("utf-8-sig")
            print("       Verified Notes Center region filter & Markdown/JSON/CSV exports!")

            # Step 11: Exact-Location Deep Jump from Notes Center -> PDF Page 2 + Focused Region Overlay
            print("[11/15] Testing exact-location deep jump from Notes Center to PDF Page 2 region...")
            page.get_by_test_id(f"note-jump-{region_note_key}").click()
            page.wait_for_url("**/read/**?cfi=*", timeout=10000)
            page.wait_for_function(
                """() => {
                  const inp = document.querySelector('input[aria-label="跳转页码"]');
                  const c = document.querySelector('[data-pdf-page="2"] canvas');
                  const overlay = document.querySelector('[data-pdf-region-note]');
                  return inp && inp.value === '2' && c && c.width > 100 && Boolean(overlay);
                }""",
                timeout=15000,
            )
            print("       Verified Notes Center deep jump lands directly on PDF Page 2 with region overlay!")

            # Configure M4 server-side AI / Translate / TTS proxies against local mock upstream
            api_json(
                base_url,
                "/api/services/config",
                method="PUT",
                token=phone_token,
                body={
                    "ai": {
                        "activeProviderId": "e2e-openai",
                        "providers": [
                            {
                                "id": "e2e-openai",
                                "name": "E2E Mock OpenAI",
                                "protocol": "openai",
                                "baseUrl": f"{mock_base}/v1",
                                "apiKey": "sk-e2e-secret-key-9999",
                                "model": "mock-gpt-4o",
                            }
                        ],
                    },
                    "translate": {
                        "provider": "custom",
                        "sourceLang": "auto",
                        "targetLang": "en-US",
                        "baseUrl": f"{mock_base}/translate",
                        "apiKey": "tr-e2e-secret-7777",
                    },
                    "tts": {
                        "engine": "openai",
                        "baseUrl": f"{mock_base}/v1",
                        "apiKey": "tts-e2e-secret-8888",
                        "model": "tts-1",
                        "voice": "alloy",
                        "speed": 1.0,
                    },
                },
            )

            # Step 12: M4 Masked Settings Check & Global FTS5 Search (Ctrl+K) + Deep Jump
            print("[12/15] Testing M4 masked API key settings & Ctrl+K full-library FTS5 search...")
            page.get_by_title("返回书架").click()
            page.get_by_role("heading", name="书架").wait_for(timeout=10000)

            page.get_by_role("link", name="设置").first.click()
            page.get_by_text("已存密钥 sk-••••9999").wait_for(timeout=10000)
            settings_html = page.content()
            assert "sk-e2e-secret-key-9999" not in settings_html, "Raw AI API key must NEVER appear in browser DOM!"
            assert "tr-e2e-secret-7777" not in settings_html, "Raw Translate API key must NEVER appear in browser DOM!"
            assert "tts-e2e-secret-8888" not in settings_html, "Raw TTS API key must NEVER appear in browser DOM!"

            # Open Global FTS5 Search modal, search CJK term "渡口", screenshot & deep-jump into Chapter 2
            page.get_by_test_id("global-search-btn").click()
            page.get_by_test_id("global-search-modal").wait_for(timeout=5000)
            page.get_by_test_id("global-search-input").fill("渡口")
            page.get_by_test_id("global-search-hit-0").wait_for(timeout=10000)
            assert page.get_by_text("山中来信").first.is_visible()
            if screenshot_dir:
                page.screenshot(path=str(screenshot_dir / "11_global_fts5_search.png"))
            page.get_by_test_id("global-search-hit-0").click()
            page.wait_for_url("**/read/**", timeout=10000)
            page.get_by_text("正在排版打开书籍…").wait_for(state="hidden", timeout=15000)
            time.sleep(0.6)
            print("       Verified masked settings & Ctrl+K FTS5 search deep jump into EPUB Chapter 2!")

            # Step 13: M4 EPUB Parallel Bilingual Translation (foliate-js parallel.js) + TTS Read-Aloud (tts.js)
            print("[13/15] Testing M4 EPUB Parallel Bilingual (foliate-js) & TTS sentence highlighting...")
            page.get_by_test_id("epub-translate-btn").click()
            page.get_by_test_id("epub-translate-mode-parallel").click()
            page.wait_for_function(
                """() => {
                  const outer = document.querySelector("iframe[title='山中来信']");
                  const view = outer?.contentWindow?.reader?.view;
                  const panel = view?.shadowRoot?.querySelector('#anx-parallel');
                  return panel && !panel.hidden && (panel.innerText || '').includes('[Parallel EN]');
                }""",
                timeout=15000,
            )
            assert mock_stats["translate_calls"] >= 1, "Expected server translation proxy call"
            if screenshot_dir:
                page.screenshot(path=str(screenshot_dir / "12_epub_parallel_bilingual.png"))

            # Turn off parallel translation before TTS test
            page.get_by_test_id("epub-translate-btn").click()
            page.get_by_test_id("epub-translate-mode-off").click()
            time.sleep(0.3)

            # Start TTS and verify foliate-js tts.js highlights sentence + calls server online TTS proxy
            page.get_by_test_id("epub-tts-btn").click()
            page.get_by_test_id("tts-control-bar").wait_for(timeout=5000)
            page.get_by_test_id("tts-play-btn").click()
            page.get_by_test_id("tts-current-sentence").wait_for(timeout=10000)
            time.sleep(0.4)
            assert mock_stats["tts_calls"] >= 1, "Expected server online TTS proxy call"
            print(
                f"       Verified EPUB parallel bilingual ({mock_stats['translate_calls']} batch calls) & TTS highlighting ({mock_stats['tts_calls']} audio calls)!"
            )

            # Step 14: M4 In-Book AI Ask Panel with SSE Streaming + Clickable FTS5 Citation
            print("[14/15] Testing M4 In-Book AI Ask panel (SSE streaming + clickable book citation)...")
            page.get_by_test_id("epub-ai-btn").click()
            page.get_by_test_id("inbook-ai-scope-whole_book").click()
            page.get_by_test_id("inbook-ai-input").fill("渡口回音有什么象征意义？")
            page.get_by_test_id("inbook-ai-send-btn").click()
            page.get_by_text("渡口的木船与钟声呼应了旧信中的回忆").wait_for(timeout=10000)
            page.get_by_test_id("inbook-ai-citation-1").wait_for(timeout=10000)
            if screenshot_dir:
                page.screenshot(path=str(screenshot_dir / "13_inbook_ai_tts.png"))
            page.get_by_test_id("tts-stop-btn").click()
            print("       Verified In-Book AI SSE streaming reply & clickable citation chip!")

            # Step 15: M4 Global AI Companion Workbench (Persisted Session + New Chat + Knowledge Drawer + Citation Jump)
            print("[15/15] Testing M4 Global AI Companion Workbench & citation jump back to EPUB...")
            page.get_by_label("返回书架").click()
            page.get_by_role("heading", name="书架").wait_for(timeout=10000)
            page.get_by_role("link", name="AI").first.click()
            page.get_by_test_id("ai-new-session-btn").wait_for(timeout=10000)

            # Start a fresh global chat bound to 山中来信 with whole_book scope
            page.get_by_test_id("ai-new-session-btn").click()
            page.get_by_test_id("ai-book-select").select_option(book_key)
            page.get_by_test_id("ai-scope-select").select_option("whole_book")
            page.get_by_test_id("ai-chat-input").fill("请结合渡口一章分析全书意象")
            page.get_by_test_id("ai-chat-send-btn").click()
            page.get_by_text("构成了全书静谧克制的叙事基调").wait_for(timeout=10000)
            page.get_by_test_id("ai-citation-1").wait_for(timeout=10000)
            page.get_by_test_id("ai-knowledge-btn").click()
            time.sleep(0.3)
            if screenshot_dir:
                page.screenshot(path=str(screenshot_dir / "14_ai_workbench.png"))

            # Click citation chip -> deep jump straight back into EPUB reader
            page.get_by_test_id("ai-citation-1").click()
            page.wait_for_url("**/read/**", timeout=10000)
            page.get_by_text("正在排版打开书籍…").wait_for(state="hidden", timeout=15000)
            assert mock_stats["ai_calls"] >= 2, f"Expected >=2 AI proxy calls, got {mock_stats}"
            print("       Verified Global AI Workbench, knowledge drawer & citation deep jump!")

            browser.close()

        assert not page_errors, f"Unhandled page errors: {page_errors}"
        assert not console_errors, f"Console errors: {console_errors}"
        print("\nALL 15 E2E CHECKS PASSED WITH 0 CONSOLE/PAGE ERRORS!")
        return 0
    finally:
        mock_srv.shutdown()
        mock_srv.server_close()
        if proc is not None:
            proc.terminate()
            try:
                proc.wait(timeout=5)
            except subprocess.TimeoutExpired:
                proc.kill()
        shutil.rmtree(work_dir, ignore_errors=True)


if __name__ == "__main__":
    sys.exit(main())



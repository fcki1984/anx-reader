#!/usr/bin/env python3
"""Run the 15 cloud checks with --dev or --binary FILE [--web-dir DIR --foliate-dir DIR].
Requires Node Playwright Core (PLAYWRIGHT=/path/to/index.mjs) and CHROME=/path/to/chromium.
E2E_SCREENSHOT_DIR stores synthetic screenshots. All services are private loopback fixtures.
"""

from __future__ import annotations

import argparse
import http.server
import json
import os
import pathlib
import secrets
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

REPO_ROOT = pathlib.Path(__file__).resolve().parents[2]
SERVER_DIR = REPO_ROOT / "server"
WEB_DIST = REPO_ROOT / "web_client" / "dist"
FOLIATE_DIR = REPO_ROOT / "assets" / "foliate-js"


def find_free_port(port: int = 0) -> int:
    with socket.socket(socket.AF_INET, socket.SOCK_STREAM) as s:
        s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
        s.bind(("127.0.0.1", port))
        s.listen(1)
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
    wav_bytes = make_silent_wav(1200)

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


# Use the same Node Playwright driver as scripts/cloud_browser_*.mjs in both modes.
BROWSER = r"""
import assert from 'node:assert/strict';
import path from 'node:path';
import fs from 'node:fs/promises';
import { setTimeout as delay } from 'node:timers/promises';
const cfg = JSON.parse(process.env.SMOKE_RUN);
const { chromium } = await import(process.env.PLAYWRIGHT || 'playwright-core');
const root = path.resolve('web_client');
const site = 'http://127.0.0.1:' + cfg.port;
const http = async (endpoint, body, method = body ? 'POST' : 'GET') => {
  const res = await fetch(cfg.api + '/api/' + endpoint, {
    method,
    headers,
    body: body ? JSON.stringify(body) : undefined,
  });
  if (!res.ok)
    throw Error(method + ' ' + endpoint + ' returned ' + res.status + ' ' + (await res.text()).slice(0, 200));
  return res.json();
};
const headers = { 'content-type': 'application/json' };
const phone = await http('auth/login', {
  mode: 'device',
  password: cfg.password,
  platform: 'android',
  deviceName: 'Pixel 9',
});
Object.assign(headers, {
  authorization: 'Bearer ' + phone.token,
  'x-anx-library': phone.libraryId,
  'x-anx-generation': phone.generation,
});
const books = (await http('books')).books;
assert.equal(books.length, 3);
const keys = Object.fromEntries(books.map((b) => [b.format.toLowerCase(), encodeURIComponent(b.bookKey)]));
const { epub, pdf, cbz } = keys;
const book = (key) => http('books/' + key);
const notes = async (key) => (await http('books/' + key + '/notes')).notes;
assert((await book(cbz)).hasCover);
const until = async (test, desc) => {
  for (let i = 0; i < 100; i++) {
    if (await test()) return;
    await delay(150);
  }
  throw Error('Timed out: ' + desc);
};
let vite, browser, page;
const errors = [],
  ranges = [],
  blocks = [],
  archive = [],
  pages = [],
  streams = [];
try {
  if (cfg.dev) {
    const { createServer } = await import(path.join(root, 'node_modules/vite/dist/node/index.js'));
    vite = await createServer({
      root,
      cacheDir: cfg.tmp + '/cache',
      configFile: path.join(root, 'vite.config.ts'),
      server: {
        host: '127.0.0.1',
        port: cfg.port,
        strictPort: true,
        hmr: false,
        watch: null,
        proxy: { '/api': { target: cfg.api } },
      },
      logLevel: 'error',
    });
    await vite.listen();
  }
  browser = await chromium.launch({
    executablePath: process.env.CHROME,
    headless: true,
    args: ['--disable-background-networking', '--host-resolver-rules=MAP * ~NOTFOUND, EXCLUDE 127.0.0.1'],
  });
  console.log('Chromium', browser.version(), cfg.dev ? 'Dart CLI + Vite' : 'prebuilt', site);
  page = await browser.newPage({ viewport: { width: 1280, height: 820 }, acceptDownloads: true });
  page.setDefaultTimeout(18000);
  await page.route(
    (u) => /^https?:$/.test(u.protocol) && u.origin !== site,
    (route) => route.abort(),
  );
  page.on('pageerror', (e) => errors.push(e.message));
  page.on('console', (m) => {
    if (m.type() === 'error' && !m.text().includes('401 (Unauthorized)')) errors.push(m.text());
  });
  page.on('request', (r) => {
    const u = new URL(r.url());
    if (/^https?:$/.test(u.protocol) && u.origin !== site) errors.push('external request ' + u.origin);
    if (decodeURIComponent(u.pathname).startsWith('/api/books/' + decodeURIComponent(cbz) + '/file'))
      archive.push(u.pathname);
    if (u.pathname.startsWith('/api/comics/') && u.pathname.includes('/page/')) pages.push(u.pathname);
  });
  page.on('response', (r) => {
    if (
      r.status() === 206 &&
      decodeURIComponent(r.url()).includes('/api/books/' + decodeURIComponent(pdf) + '/file')
    )
      ranges.push(r.headers()['content-range']);
    const endpoint = new URL(r.url()).pathname;
    if (r.status() === 200 && decodeURIComponent(endpoint).startsWith('/api/pdf/' + decodeURIComponent(pdf) + '/block/'))
      blocks.push({ index: Number(endpoint.split('/').pop()), etag: r.headers().etag, url: r.url() });
    if (endpoint === '/api/ai/chat/stream' && r.ok()) streams.push(r.headers()['content-type']);
    if (r.status() >= 400 && !(r.status() === 401 && endpoint === '/api/auth/me'))
      errors.push('HTTP ' + r.status() + ' ' + endpoint);
  });
  const button = (name) => page.getByRole('button', { name, exact: true });
  const test = (id) => page.getByTestId(id);
  const title = (title) => page.getByTitle(title, { exact: true });
  const nav = (name) =>
    page.getByRole('navigation', { name: '主导航' }).getByRole('link', { name, exact: true }).click();
  const shot = async (name) => {
    if (cfg.evidence) await page.screenshot({ path: path.join(cfg.evidence, name + '.png') });
  };
  const shelf = async (category = '书籍') => {
    await page.getByRole('heading', { name: '书架', exact: true }).waitFor();
    await button(category).click();
    await page.getByLabel(category === '漫画' ? '打开starlight_manga' : '打开山中来信', { exact: true }).waitFor();
  };
  const open = async (name) => {
    await page.getByLabel('打开' + name, { exact: true }).click();
    await page.waitForURL('**/read/**');
  };
  const prose = async (text) =>
    page.waitForFunction((text) => {
      const r = document.querySelector('iframe')?.contentWindow.reader?.view;
      return (
        !!r?.lastLocation?.cfi && r.renderer.getContents().some((c) => c.doc.body.innerText.includes(text))
      );
    }, text);
  const position = () =>
    page.evaluate(() => document.querySelector('iframe').contentWindow.reader.view.lastLocation.cfi);
  console.log('[2/15] Login and five navigation tabs');
  await page.goto(site);
  await page.locator('input[type=password]').fill(cfg.password);
  await button('进入书库').click();
  await shelf();
  for (const width of [390, 1280]) {
    await page.setViewportSize({ width, height: 820 });
    const rail = page.getByRole('navigation', { name: '主导航' });
    for (const name of ['书架', '统计', 'AI 对话', '笔记', '设置'])
      await rail.getByRole('link', { name, exact: true }).waitFor();
    const box = await rail.boundingBox();
    assert.equal(box.width > box.height, width === 390);
  }
  await page.getByLabel('打开architecture_guide', { exact: true }).waitFor();
  assert.equal(await page.getByLabel('打开starlight_manga', { exact: true }).count(), 0);
  await shelf('漫画');
  assert.equal(await page.getByLabel('打开山中来信', { exact: true }).count(), 0);
  await shelf();
  await shot('01_bookshelf');
  console.log('[3/15] Live Foliate EPUB text');
  await open('山中来信');
  await prose('他把信折好');
  await shot('02_reader_epub');
  console.log('[4/15] EPUB page turns and persisted resume');
  const initial = await position();
  for (let i = 0; i < 2; i++) {
    const previous = await position();
    await title('下一页 (→)').click();
    await until(async () => (await position()) !== previous, 'page turn');
    await delay(350);
  }
  const saved = await position();
  assert.notEqual(saved, initial);
  await until(async () => {
    const b = await book(epub);
    return b.lastReadPosition === saved && b.readingPercentage > 0;
  }, 'persist EPUB');
  await page.reload();
  await until(
    async () =>
      page.evaluate(
        (cfi) => document.querySelector('iframe')?.contentWindow.reader?.view?.lastLocation?.cfi === cfi,
        saved,
      ),
    'restored CFI ' + saved,
  );
  console.log('[5/15] TOC, paper color, progress SSE and concurrent thought');
  await title('目录与书签').click();
  await page.locator('aside').getByText('第二章 渡口回音').click();
  await prose('渡口的木船');
  await title('排版与主题').click();
  await button('羊皮纸').click();
  await page.getByText('自定义主题与背景', { exact: true }).click();
  await until(
    async () => (await page.getByLabel('纸色', { exact: true }).inputValue()) === '#fbfbf3',
    'paper color',
  );
  await shot('03_reader_style');
  await button('关闭排版').click();
  // A chapter jump stores its original target. The current visible range
  // can change when opening the style panel, even without turning a page.
  await until(async () => (await book(epub)).lastReadPosition?.includes('/6/4'), 'chapter two save');
  console.log('Chapter 2 anchor', (await book(epub)).lastReadPosition, 'viewport', await position());
  const current = await book(epub);
  const now = Date.now(),
    stamp = (t, n) => String(t).padStart(15, '0') + '-0000-' + n;
  const seed = stamp(now - 5000, 'web_seed'),
    prior = stamp(now - 2000, 'web_tab'),
    mobile = stamp(now, phone.deviceId);
  const when = new Date(now).toISOString();
  const noteKey = 'note_e2e_conflict_1';
  const pushTime = performance.now();
  const push = await http('sync/push', {
    idempotencyKey: crypto.randomUUID(),
    books: [
      {
        ...current,
        baseProgressHlc: current.progressHlc,
        lastReadPosition: initial,
        readingPercentage: 0.77,
        progressUpdateTimeIso: when,
        progressHlc: mobile,
      },
    ],
    notes: [
      {
        noteKey,
        bookKey: current.bookKey,
        cfi: initial,
        type: 'thought:v1:me:th1',
        content: '他把信折好，又放回抽屉。',
        chapter: '第一章 初雪与旧信',
        color: '66CCFF',
        styleHlc: seed,
        readerNote: '手机离线写的版本',
        readerNoteHlc: mobile,
        updateTimeIso: when,
        isDeleted: false,
        deleteHlc: seed,
        thoughtVersions: {
          heads: { [mobile]: '手机离线写的版本', [prior]: '网页离线写的版本' },
          seen: [seed],
        },
      },
    ],
  });
  assert.equal(push.changedBooks, 1);
  const warning = page.locator('[data-reading-alert="warning"]');
  await warning.waitFor();
  const elapsed = Math.ceil(performance.now() - pushTime);
  console.log('SSE push to sync warning (ms)', elapsed);
  assert(elapsed <= 1000);
  assert.equal(await button('跳转').count(), 0);
  await prose('渡口的木船');
  assert.equal((await book(epub)).lastReadPosition, initial);
  await warning.click();
  const details = page.getByRole('dialog', { name: '同步详情' });
  await details.getByText(/山中来信.*云端位置已更新/).waitFor();
  await details.getByRole('button', { name: /使用本地位置/ }).waitFor();
  const cloud = button('使用云端位置（77%）');
  await cloud.waitFor();
  await shot('04_sse_sync_choice');
  await cloud.click();
  await details.waitFor({ state: 'hidden' });
  await prose('他把信折好');
  await until(async () => (await position()) === initial, 'selected cloud position');
  await title('目录与书签').click();
  await page.locator('aside').getByText('第二章 渡口回音').click();
  await prose('渡口的木船');
  await title('笔记与想法').click();
  await page.getByText('存在冲突').first().click();
  await page.getByRole('dialog', { name: '笔记预览' })
    .getByRole('button', { name: '查看/编辑想法' }).click();
  const conflict = page.getByText(/检测到跨端离线并发修改/);
  await conflict.waitFor();
  assert.equal(await button('采用此版').count(), 2);
  await shot('05_thought_conflict');
  await button('采用此版').first().click();
  await conflict.waitFor({ state: 'hidden' });
  await until(
    async () => (await notes(epub)).some((n) => n.noteKey === noteKey && !n.hasConflict),
    'resolved thought',
  );
  await button('关闭想法面板').click();
  console.log('[6/15] Indigo palette, devices and SQLite hot backup');
  await button('返回书架').click();
  await shelf();
  await nav('设置');
  await button('靛蓝').click();
  await page.waitForFunction(
    () =>
      getComputedStyle(document.documentElement).getPropertyValue('--anx-primary').trim().toUpperCase() ===
      '#4055A1',
  );
  await button('同步').click();
  await page.getByText('Pixel 9', { exact: true }).waitFor();
  await button('存储').click();
  await button('立即备份数据库').click();
  await page.getByText(/热备份已完成/).waitFor();
  await shot('06_settings_indigo');
  await button('外观').click();
  await button('松绿').click();
  console.log('[7/15] PDF byte ranges, selection text, resume and region');
  await nav('书架');
  await shelf();
  await open('architecture_guide');
  const rendered = (n) =>
    page.waitForFunction((n) => {
      const c = document.querySelector('[data-pdf-page="' + n + '"] canvas');
      return c?.width > 100 && document.querySelector('[aria-label="跳转页码"]').value === String(n);
    }, n);
  await rendered(1);
  await page.waitForFunction(() =>
    document.querySelector('.anx-pdf-text-layer')?.innerText.includes('Anx Cloud PDF Range Streaming'),
  );
  // Current editions use versioned 64 KiB blocks. Also verify the legacy
  // Range path directly from the logged-in page against the same edition.
  const edition = await book(pdf);
  assert(new Set(blocks.map((b) => b.index)).size >= 2, 'expected multiple PDF blocks');
  for (const { index, etag } of blocks) {
    const start = index * 65536;
    assert.equal(etag, '"' + edition.fileSha256 + '-' + start + '-' + Math.min(start + 65536, edition.fileSizeBytes) + '"');
  }
  const query = new URL(blocks[0].url).search;
  const signature = await page.evaluate(async (url) => {
    const r = await fetch(url, { headers: { Range: 'bytes=0-7' } });
    return [r.status, r.headers.get('content-range'), await r.text()];
  }, '/api/books/' + pdf + '/file' + query);
  assert.deepEqual(signature, [206, 'bytes 0-7/' + edition.fileSizeBytes, '%PDF-1.4']);
  assert(
    ranges.some((r) => /^bytes \d+-\d+\/\d+$/.test(r)),
    'expected real 206 byte ranges',
  );
  await title('下一页').click();
  await rendered(2);
  await until(async () => (await book(pdf)).lastReadPosition === 'epubcfi(/6/4)', 'PDF progress');
  await page.reload();
  await rendered(2);
  await test('pdf-region-mode-btn').click();
  const layer = test('pdf-region-layer-2');
  await layer.waitFor();
  const box = await layer.boundingBox();
  assert(box.width > 100 && box.height > 100);
  await page.mouse.move(box.x + box.width * 0.14, box.y + box.height * 0.28);
  await page.mouse.down();
  await page.mouse.move(box.x + box.width * 0.86, box.y + box.height * 0.54, { steps: 8 });
  await page.mouse.up();
  await page.getByPlaceholder('区域标题/摘录摘要').fill('核心架构框选');
  await page.getByPlaceholder(/写下你的想法/).fill('扫描页公式与图示批注');
  await test('pdf-region-save-btn').click();
  const overlays = page.locator('[data-pdf-region-note]');
  await overlays.first().waitFor();
  await until(async () => (await notes(pdf)).length === 1, 'PDF region');
  const [region] = await notes(pdf);
  assert.match(region.cfi, /^pdf-rect:v1:p=2&r=/);
  assert.equal(region.content, '核心架构框选');
  assert.equal(region.readerNote, '扫描页公式与图示批注');
  await title('笔记与批注').click();
  await page.getByText('核心架构框选', { exact: true }).first().waitFor();
  await shot('07_pdf_reader');
  // Leave the book on a different page so reopening from Notes cannot pass by resuming.
  await button('关闭 PDF 面板').click();
  await title('上一页').click();
  await rendered(1);
  await until(async () => (await book(pdf)).lastReadPosition === 'epubcfi(/6/2)', 'leave PDF on first page');
  console.log('PDF blocks', blocks.length, 'explicit 206 responses', ranges.length, 'region', region.cfi);

  console.log('[8/15] CBZ streaming, RTL, split, pair, strip and resume');
  await title('返回书架').click();
  await shelf('漫画');
  await open('starlight_manga');
  const comic = (n, w) =>
    page.waitForFunction(
      ([n, w]) => {
        const img = document.querySelector('[data-comic-page="' + n + '"] img');
        return img?.complete && img.naturalWidth === w && img.naturalHeight === 720;
      },
      [n, w],
    );
  await comic(1, 480);
  assert(pages.length > 0);
  assert.deepEqual(archive, []);
  await title('漫画阅读设置').click();
  await test('comic-mode-rtl').click();
  await page.locator('[data-testid="comic-mode-rtl"][aria-pressed="true"]').waitFor();
  await title('关闭').click();
  assert.equal(await page.locator('footer button[title]').first().getAttribute('title'), '下一页');
  await title('下一页').click();
  await comic(2, 1200);
  await title('漫画阅读设置').click();
  await test('comic-split-btn').click();
  await page.locator('[data-comic-page="2"][data-comic-split="right"]').waitFor();
  await shot('08_comic_reader');
  await test('comic-mode-double').click();
  await page.locator('[data-testid="comic-mode-double"][aria-pressed="true"]').waitFor();
  await test('comic-mode-webtoon').click();
  await comic(3, 480);
  await test('comic-mode-ltr').click();
  await test('comic-mode-single').click();
  await page.locator('[data-testid="comic-mode-single"][aria-pressed="true"]').waitFor();
  await title('关闭').click();
  await comic(2, 1200);
  await until(async () => (await book(cbz)).lastReadPosition?.startsWith('cbz:1:2:3:'), 'CBZ position');
  await page.reload();
  await comic(2, 1200);
  assert.deepEqual(archive, []);
  console.log('CBZ page requests', pages.length, 'archive downloads', archive.length);
  console.log('[9/15] Statistics chart, periods, heatmap and daily time');
  await title('返回书架').click();
  await shelf();
  await nav('统计');
  await page.getByRole('heading', { name: '阅读统计' }).waitFor();
  await page.locator('.recharts-wrapper svg').first().waitFor();
  await page
    .getByText(/年阅读热力图/)
    .first()
    .waitFor();
  for (const period of ['month', 'year', 'all', 'week']) await test('stats-period-' + period).click();
  await test('stats-add-time-btn').click();
  const editor = page.getByRole('dialog');
  await editor.getByLabel('分钟').fill('45');
  await editor.getByLabel('秒', { exact: true }).fill('0');
  const confirmTime = (d) => d.accept();
  page.once('dialog', confirmTime);
  await test('stats-save-time-btn').click();
  page.off('dialog', confirmTime);
  const day = page.locator('[data-testid^="rt-row-"]').filter({ hasText: '00:45:00' });
  await day.first().waitFor();
  await page.reload();
  await day.first().waitFor();
  await shot('09_statistics_dashboard');
  console.log('[10/15] Notes filter and Markdown, JSON, CSV downloads');
  await nav('笔记');
  await page.getByRole('heading', { name: '笔记中心' }).waitFor();
  await page
    .getByText(/他把信折好/)
    .first()
    .waitFor();
  await page.getByText('核心架构框选', { exact: true }).first().waitFor();
  await test('notes-filter-regions').click();
  await test('note-card-' + region.noteKey).waitFor();
  assert.equal(await page.getByText(/他把信折好/).count(), 0);
  await shot('10_notes_center');
  const download = async (fmt) => {
    await button('导出').click();
    const [dl] = await Promise.all([page.waitForEvent('download'), test('notes-export-' + fmt).click()]);
    return fs.readFile(await dl.path());
  };
  const md = (await download('md')).toString();
  assert(md.includes('# Anx Reader 笔记导出') && md.includes(region.content));
  const json = JSON.parse((await download('json')).toString());
  assert.equal(json.count, 1);
  assert.equal(json.notes[0].cfi, region.cfi);
  const csv = (await download('csv')).toString();
  assert(csv.startsWith('\uFEFFBook Title,Author,Type') && csv.includes(region.content));

  console.log('[11/15] Preview PDF note and open the exact region');
  await test('note-jump-' + region.noteKey).click();
  await button('从这里继续读').click();
  await page.waitForURL((u) => u.searchParams.get('cfi') === region.cfi);
  await rendered(2);
  await overlays.first().waitFor();
  assert.equal(await overlays.first().getAttribute('data-pdf-region-note'), region.noteKey);
  const base = cfg.upstream + '/v1';
  const secrets = ['sk-e2e-secret-key-9999', 'tr-e2e-secret-7777', 'tts-e2e-secret-8888'];
  await http(
    'services/config',
    {
      ai: {
        activeProviderId: 'e2e-openai',
        providers: [
          {
            id: 'e2e-openai',
            name: 'E2E Mock OpenAI',
            protocol: 'openai',
            baseUrl: base,
            apiKey: secrets[0],
            model: 'mock-gpt-4o',
          },
        ],
      },
      translate: {
        provider: 'custom',
        sourceLang: 'auto',
        targetLang: 'en-US',
        baseUrl: cfg.upstream + '/translate',
        apiKey: secrets[1],
      },
      tts: { engine: 'openai', baseUrl: base, apiKey: secrets[2], model: 'tts-1', voice: 'alloy', speed: 1 },
    },
    'PUT',
  );
  console.log('[12/15] Return to the filtered note, masked credentials, Ctrl+K, preview and chapter jump');
  await title('返回笔记').click();
  await page.getByRole('heading', { name: '笔记中心' }).waitFor();
  await test('note-card-' + region.noteKey).waitFor();
  assert.equal(await page.getByText(/他把信折好/).count(), 0, 'region filter lost on reader return');
  await nav('书架');
  await shelf();
  await nav('设置');
  await button('AI 设置').click();
  await button('供应商配置中心').click();
  await page.getByText('已存密钥 ••••••', { exact: true }).first().waitFor();
  const masked =
    JSON.stringify(await http('services/config')) +
    (await page.content()) +
    (await page.locator('input').evaluateAll((fields) => fields.map((f) => f.value).join('|')));
  assert(
    secrets.every((value) => !masked.includes(value)),
    'unmasked fixture secret',
  );
  await page.keyboard.press('Control+k');
  await test('global-search-modal').waitFor();
  await test('global-search-input').fill('渡口');
  const hit = page.locator('[data-testid^="global-search-hit-"]').filter({ hasText: '山中来信' }).first();
  await hit.waitFor();
  await shot('11_global_fts5_search');
  await hit.click();
  await test('global-search-preview').waitFor();
  await test('global-search-continue').click();
  await prose('渡口的木船');
  console.log('[13/15] Foliate parallel translation and online TTS');
  await test('epub-translate-btn').click();
  await test('epub-translate-mode-parallel').click();
  await page.waitForFunction(() => {
    const panel = document
      .querySelector('iframe')
      ?.contentWindow.reader?.view?.shadowRoot?.querySelector('#anx-parallel');
    return panel && !panel.hidden && panel.innerText.includes('[Parallel EN]');
  });
  await shot('12_epub_parallel_bilingual');
  await test('epub-translate-btn').click();
  await test('epub-translate-mode-off').click();
  await test('epub-tts-btn').click();
  await test('tts-control-bar').waitFor();
  await page.getByLabel('朗读引擎').selectOption('online');
  await test('tts-play-btn').click();
  await test('tts-current-sentence').waitFor();
  await page.waitForFunction(() => {
    const view = document.querySelector('iframe').contentWindow.reader.view;
    const current = view.tts?.currentDetail();
    return (
      current?.cfi?.startsWith('epubcfi(/6/4') &&
      current.cfi === view.oldValue &&
      current.text.trim() === document.querySelector('[data-testid="tts-current-sentence"]')?.innerText.trim()
    );
  });
  await test('tts-control-bar')
    .getByText(/本次音频 · [1-9]/)
    .waitFor();
  await test('tts-stop-btn').click();
  await title('关闭朗读').click();

  console.log('[14/15] In-book AI with streamed answer and citation');
  await test('epub-ai-btn').click();
  const parameters = page.locator('summary[aria-label="对话参数"]');
  await parameters.click();
  await test('inbook-ai-scope-whole_book').click();
  await parameters.click();
  await test('inbook-ai-input').fill('渡口回音有什么象征意义？');
  await test('inbook-ai-send-btn').click();
  await page
    .locator('[data-chat-answer]')
    .getByText(/渡口的木船与钟声呼应了旧信中的回忆/)
    .first()
    .waitFor();
  await test('inbook-ai-citation-1').waitFor();
  await shot('13_inbook_ai_tts');
  await test('inbook-ai-citation-1').click();
  const preview = page.getByRole('dialog', { name: '出处预览' });
  await preview.waitFor();
  await preview.getByRole('button', { name: '关闭', exact: true }).click();

  console.log('[15/15] Saved session, new global chat, knowledge and citation jump');
  await button('返回书架').click();
  await shelf();
  await nav('AI 对话');
  const conversations = async () => (await http('ai/sessions')).sessions;
  await until(async () => (await conversations()).length === 1, 'committed in-book session');
  await test('ai-new-session-btn').click();
  await page.locator('summary[aria-label="添加引用、附图或关联书籍"]').click();
  await test('ai-book-select').selectOption(decodeURIComponent(epub));
  await parameters.click();
  await test('ai-scope-select').selectOption('whole_book');
  await parameters.click();
  await test('ai-chat-input').fill('请结合渡口一章分析全书意象');
  await test('ai-chat-send-btn').click();
  await page
    .locator('[data-chat-answer]')
    .getByText(/构成了全书静谧克制的叙事基调/)
    .first()
    .waitFor();
  await test('ai-citation-1').waitFor();
  await page.locator('summary[aria-label="会话菜单"]').click();
  await test('ai-knowledge-btn').click();
  await button('关闭伴读设置').waitFor();
  await shot('14_ai_workbench');
  await button('关闭伴读设置').click();
  await until(async () => (await conversations()).length === 2, 'second committed session');
  assert.equal(streams.length, 2);
  assert(streams.every((s) => s?.startsWith('text/event-stream')));
  await test('ai-citation-1').click();
  await preview.getByRole('button', { name: '从这里继续读' }).click();
  await prose('渡口的木船');
  assert.match(await position(), /^epubcfi\(\/6\/4/);
  assert.deepEqual(archive, []);
  assert.deepEqual(errors, []);
  console.log('PASS no page or console errors');
} catch (error) {
  console.error('Browser errors:', errors);
  if (page) {
    console.error(
      (
        await page
          .locator('body')
          .innerText()
          .catch(() => '')
      ).slice(0, 1300),
    );
    if (cfg.evidence) await page.screenshot({ path: path.join(cfg.evidence, 'error.png') }).catch(() => {});
  }
  throw error;
} finally {
  await browser?.close();
  await vite?.close();
}
"""


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    mode = parser.add_mutually_exclusive_group(required=True)
    mode.add_argument("--dev", action="store_true", help="Dart CLI and a private Vite development server")
    mode.add_argument("--binary", type=pathlib.Path, help="already-built server executable, with packaged web assets")
    parser.add_argument("--web-dir", type=pathlib.Path, default=WEB_DIST)
    parser.add_argument("--foliate-dir", type=pathlib.Path, default=FOLIATE_DIR)
    parser.add_argument("--origin", default="http://127.0.0.1:0",
                        help="loopback origin to bind, not a running site (default: random port)")
    args = parser.parse_args()
    try:
        origin = urllib.parse.urlsplit(args.origin)
    except ValueError as error:
        parser.error(str(error))
    if (origin.scheme != "http" or origin.hostname != "127.0.0.1" or origin.username is not None
            or origin.password is not None or origin.path not in ("", "/") or origin.query or origin.fragment):
        parser.error("Use http://127.0.0.1:PORT. This script starts its own disposable library.")
    if not args.dev and not (
        args.binary.is_file() and os.access(args.binary, os.X_OK)
        and (args.web_dir / "index.html").is_file()
        and (args.foliate_dir / "src" / "book.js").is_file()
    ):
        parser.error("Supply existing --binary, --web-dir and --foliate-dir artifacts. No builds are performed.")
    evidence = os.environ.get("E2E_SCREENSHOT_DIR") or os.environ.get("EVIDENCE")
    if evidence:
        evidence = str(pathlib.Path(evidence).resolve())
        pathlib.Path(evidence).mkdir(parents=True, exist_ok=True)
    env = {k: v for k, v in os.environ.items() if not k.startswith("ANX_")}
    password = "smoke-" + secrets.token_urlsafe(24)
    try:
        port = find_free_port(origin.port or 0)
    except (OSError, ValueError) as error:
        parser.error(f"Cannot bind requested loopback port: {error}")
    server_port = find_free_port() if args.dev else port
    while args.dev and port == server_port:
        server_port = find_free_port()
    base_url = f"http://127.0.0.1:{server_port}"
    with tempfile.TemporaryDirectory(prefix="anx-cloud-smoke-") as tmp:
        work = pathlib.Path(tmp)
        mock, mock_url, calls = start_mock_m4_upstream()
        proc = None
        try:
            print("[1/15] Temporary library, CLI import of EPUB, PDF and CBZ", flush=True)
            data = ["--data-dir", str(work / "data")]
            commands = [[*data, "init-auth", "--password", password]]
            for filename, build in [
                ("sample_book.epub", build_sample_epub), ("architecture_guide.pdf", build_sample_pdf),
                ("starlight_manga.cbz", build_sample_cbz),
            ]:
                book = work / filename
                build(book)
                commands.append([*data, "import-file", "--file", str(book)])
            serve = [*data, "serve", "--host", "127.0.0.1", "--port", str(server_port)]
            if args.dev:
                # The CLI closes each import before returning. Load the SDK once
                # for all five invocations, just like running each command in turn.
                driver = work / "smoke.dart"
                driver.write_text(
                    "import 'dart:convert'; import 'dart:io';\n"
                    f"import '{(SERVER_DIR / 'bin/server.dart').as_uri()}' as cli;\n"
                    "Future<void> main(List<String> args) async {\n"
                    "  for (final argv in jsonDecode(args.single)) {\n"
                    "    await cli.main(List<String>.from(argv)); if (exitCode != 0) return;\n"
                    "  }\n}\n", encoding="utf-8")
                cmd = ["dart", f"--packages={SERVER_DIR / '.dart_tool/package_config.json'}",
                       str(driver), json.dumps([*commands, serve])]
            else:
                binary = str(args.binary.resolve())
                for command in commands:
                    subprocess.run([binary, *command], check=True, env=env, cwd=work)
                cmd = [binary, *serve, "--web-dir", str(args.web_dir.resolve()),
                       "--foliate-dir", str(args.foliate_dir.resolve())]
            proc = subprocess.Popen(cmd, cwd=work, env=env)
            health = urllib.request.build_opener(urllib.request.ProxyHandler({}))
            end = time.monotonic() + 180
            while proc.poll() is None and time.monotonic() < end:
                try:
                    with health.open(base_url + "/api/health", timeout=2) as res:
                        if json.load(res).get("status") == "ok":
                            break
                except OSError:
                    pass
                time.sleep(0.25)
            else:
                raise RuntimeError(f"Local server startup failed, status {proc.poll()}")
            env["SMOKE_RUN"] = json.dumps(dict(
                dev=args.dev, port=port, api=base_url, password=password, upstream=mock_url,
                evidence=evidence, tmp=tmp,
            ))
            subprocess.run(["node", "--input-type=module"], input=BROWSER, text=True,
                           cwd=REPO_ROOT, env=env, check=True, timeout=420)
            print("Local fixture calls", calls)
            if calls["ai_calls"] < 2 or not calls["translate_calls"] or not calls["tts_calls"]:
                raise RuntimeError("One or more local model, translation or speech proxies were not exercised")
            print("PASS all 15 stages", "Dart CLI + Vite" if args.dev else "existing server + web artifacts")
        finally:
            mock.shutdown()
            mock.server_close()
            if proc is not None and proc.poll() is None:
                proc.terminate()
                try:
                    proc.wait(timeout=5)
                except subprocess.TimeoutExpired:
                    proc.kill()
                    proc.wait()
    return 0


if __name__ == "__main__":
    sys.exit(main())

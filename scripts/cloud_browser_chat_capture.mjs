// Run at the 2.1 repo root. All instances, libraries and accounts are temporary.
import assert from 'node:assert/strict';
import { execFileSync, spawn } from 'node:child_process';
import fs from 'node:fs/promises';
import { once } from 'node:events';
import path from 'node:path';
import http from 'node:http';
import { setTimeout as delay } from 'node:timers/promises';
const root = process.cwd();
const web = path.join(root, 'web_client');
const { createServer } = await import(web + '/node_modules/vite/dist/node/index.js');
const work = process.env.TMPDIR || (await import('node:os')).tmpdir();
const { chromium, webkit } = await import(process.env.PLAYWRIGHT || 'playwright-core');
const output = process.env.EVIDENCE;
if (!output) throw new Error('Set EVIDENCE to a disposable directory');
await fs.mkdir(output, { recursive: true });
const dir = await fs.mkdtemp(path.join(work, 'anx-chat-capture-'));
const host = '127.0.0.1';
const password = crypto.randomUUID();
const serverDir = path.join(root, 'server');
const args = ['bin/server.dart', '--data-dir', dir];
let server, browser, vite, page, upstream;
const wait = async (f, ms = 40000) => {
  const end = Date.now() + ms;
  let last;
  do {
    try {
      if (await f()) return;
    } catch (e) {
      last = e;
    }
    await delay(120);
  } while (Date.now() < end);
  throw last || Error('timed out ' + f);
};
const port = async () => {
  const s = http.createServer();
  s.listen(0, host);
  await once(s, 'listening');
  const p = s.address().port;
  s.close();
  await once(s, 'close');
  return p;
};
try {
  const init = spawn('dart', [...args, 'init-auth', '--password', password], {
    cwd: serverDir,
    stdio: 'ignore',
  });
  assert.equal((await once(init, 'exit'))[0], 0);
  const p = await port(),
    address = 'http://' + host + ':' + p;
  server = spawn('dart', [...args, 'serve', '--host', host, '--port', String(p)], {
    cwd: serverDir,
    detached: true,
    stdio: 'ignore',
  });
  await wait(async () => (await fetch(address + '/api/health')).ok, 120000);
  vite = await createServer({
    root: web,
    configFile: path.join(web, 'vite.config.ts'),
    cacheDir: dir + '/vite-cache',
    server: {
      host,
      port: await port(),
      strictPort: true,
      watch: null,
      hmr: false,
      proxy: { '/api': { target: address } },
    },
    logLevel: 'error',
  });
  await vite.listen();
  const url = vite.resolvedUrls.local[0];
  browser = process.env.WEBKIT
    ? await webkit.launch({ executablePath: process.env.WEBKIT })
    : await chromium.launch({
        executablePath: process.env.CHROME || '/tmp/chromium',
        headless: true,
        args: [
          '--no-sandbox',
          '--disable-gpu',
          '--disable-background-networking',
          '--host-resolver-rules=MAP * ~NOTFOUND, EXCLUDE 127.0.0.1',
        ],
      });
  const version = browser.version();
  console.log(process.env.WEBKIT ? 'WebKit' : 'Chromium', version);
  page = await browser.newPage({ viewport: { width: 390, height: 800 }, timezoneId: 'Asia/Shanghai' });
  const errors = [];

  page.on('request', (req) => {
    const u = new URL(req.url());

    if (u.origin !== new URL(url).origin && u.protocol.startsWith('http')) errors.push('external request');
  });
  page.on('response', async (res) => {
    const { pathname } = new URL(res.url());
    if (pathname === '/api/ai/attachment' && !res.ok()) errors.push('attachment ' + res.status());
    if (pathname.startsWith('/api/ai/') && (!res.ok() || process.env.DETAIL))
      console.log(res.status(), pathname, res.ok() ? '' : (await res.text().catch(() => '')).slice(0, 100));
  });
  page.on('requestfailed', (req) => {
    if (req.url().includes('/api/ai/chat/stream')) errors.push(req.failure().errorText);
  });
  page.on('pageerror', (e) => {
    errors.push(e.message);
    console.error(e.message);
  });
  page.setDefaultTimeout(15000);
  const snap = async (name) => {
    await page.waitForTimeout(300);
    const widths = await page.evaluate(() => [document.documentElement.scrollWidth, innerWidth]);
    assert(widths[0] <= widths[1]);
    await page.screenshot({ path: output + '/' + version.split('.')[0] + '-' + name + '.png' });
  };
  const api = async (method, path, body, headers = {}) => {
    const r = await fetch(address + '/api/' + path, {
      method,
      headers: { 'Content-Type': 'application/json', ...headers },
      body: body === undefined ? undefined : JSON.stringify(body),
    });
    const json = await r.json();
    assert(r.ok, path + ' ' + JSON.stringify(json));
    return json;
  };
  const phone = await api('POST', 'auth/login', {
    mode: 'device',
    password,
    deviceName: '合成手机',
    platform: 'android',
  });
  const headers = {
    authorization: 'Bearer ' + phone.token,
    'x-anx-library': phone.libraryId,
    'x-anx-generation': phone.generation,
  };
  const read = (path) => api('GET', path, undefined, headers);
  const button = (name) => page.getByRole('button', { name, exact: true });
  const nav = page.getByRole('navigation', { name: '主导航' });
  const tab = (name) => nav.getByRole('link', { name, exact: true }).click();
  await page.goto(url);
  await page.locator('input[type=password]').waitFor();

  await page.locator('input[type=password]').fill(password);
  await page.locator('form button[type=submit]').click();
  await nav.waitFor();
  assert.equal(await nav.getByRole('link').count(), 5);
  assert.deepEqual((await read('preferences/values/appearance')).values, {});
  console.log('PASS empty library login and no default write');

  const hits = [];
  upstream = http.createServer(async (req, res) => {
    const chunks = [];
    for await (const chunk of req) chunks.push(chunk);
    const data = JSON.parse(Buffer.concat(chunks).toString());
    hits.push(data);
    const message = {
      role: 'assistant',
      content: data.messages[0]?.content?.includes('阅读摘要')
        ? '早先的简短摘要'
        : '合成答复第' + hits.length + '次',
    };
    res.setHeader('content-type', 'application/json; charset=utf-8');
    res.end(JSON.stringify({ choices: [{ message }] }));
  });
  upstream.listen(0, host);
  await once(upstream, 'listening');
  await api(
    'PUT',
    'services/config',
    {
      ai: {
        activeProviderId: 'test',
        providers: [
          {
            id: 'test',
            name: '本地模拟',
            model: 'dialog',
            protocol: 'openai',
            baseUrl: 'http://127.0.0.1:' + upstream.address().port + '/v1',
          },
        ],
      },
    },
    headers,
  );
  const pdf = path.join(dir, 'sample.pdf');
  execFileSync('dart', ['server/test/pdf_fixture.dart', pdf]);
  const upload = await fetch(address + '/api/books/import', {
    method: 'POST',
    headers: { ...headers, 'x-filename': 'sample.pdf' },
    body: await fs.readFile(pdf),
  });
  assert(upload.ok, 'pdf import');
  const key = (await upload.json()).bookKey;

  const { makeEpub } = await import('./cloud_browser_epub_fixture.mjs');
  const epub = await fetch(address + '/api/books/import', {
    method: 'POST',
    headers: { ...headers, 'x-filename': 'sample.epub' },
    body: makeEpub('海上明月'),
  });
  assert(epub.ok);
  const epubKey = (await epub.json()).bookKey;
  const open = async (id) => page.goto(url + 'read/' + encodeURIComponent(id));
  await tab('AI 会话');
  await page.getByTestId('ai-chat-input').waitFor();
  assert.equal(await button('截取当前页').count(), 0);
  await open(epubKey);
  const frame = page.locator('iframe').first();
  const inside = page.getByTestId('inbook-ai-input');
  const dialog = page.getByRole('dialog', { name: '当前页预览' });
  const selected = page.getByAltText('待发送的图片');
  const capture = async () => {
    if (!await button('截取当前页').isVisible())
      await page.locator('.anx-chat-add > summary').click();
    await button('截取当前页').click();
    const image = dialog.getByAltText('待确认的当前页');
    await image.waitFor();
    await image.evaluate((img) => img.decode());
    const sizes = await image.evaluate((img) => [img.naturalWidth, img.naturalHeight]);
    assert(Math.min(...sizes) > 200 && Math.max(...sizes) <= 1600);
    return image.getAttribute('src');
  };
  const ai = async () => {
    await page.getByTitle('书内 AI 对话', { exact: true }).click();
    await wait(() => inside.isEnabled());
    await delay(1900);
  };
  const location = () =>
    frame.evaluate((f) => {
      const v = f.contentWindow.reader.view;
      return { cfi: v.lastLocation.cfi, text: v.lastLocation.range.toString().replace(/\s/g, '') };
    });
  const send = async (expected, question = '请描述这张截图。') => {
    const count = hits.length;
    await inside.fill(question);
    assert(await page.getByTestId('inbook-ai-send-btn').isEnabled());
    // The response can already be in the database while the last SSE
    // packet is still on the wire. Let this send finish before closing.
    const streamFinished = page.waitForEvent('requestfinished', (request) =>
      request.url().includes('/api/ai/chat/stream'),
    );
    await page.getByTestId('inbook-ai-send-btn').click();
    await streamFinished;
    await page.getByTestId('inbook-ai-send-btn').waitFor();
    await wait(() => hits.length === count + 1);
    const wire = JSON.stringify(hits.at(-1));
    assert.equal(wire.split(expected.split(',')[1]).length, 2);
    assert(wire.includes(question || '已附图片'));
    await wait(async () =>
      page
        .getByAltText('对话附图')
        .first()
        .evaluate((img) => img.naturalWidth > 200),
    );
    await wait(async () => (await selected.count()) === 0);
    await wait(async () => {
      const completed = (await read('ai/sessions')).sessions.filter((s) => s.messages.length === 2);
      if (completed.length !== count + 1) return false;
      const image = page.getByAltText('对话附图').first();
      const ref = new URL(await image.getAttribute('src'), url).searchParams;
      return completed.some((session) => session.id === ref.get('sessionId') &&
        session.revision === Number(ref.get('revision'))) && await image.evaluate((img) => img.naturalWidth > 200);
    });
    console.log('PASS the displayed attachment resolves to the completed session revision');
    assert(!JSON.stringify(await read('ai/sessions')).includes(expected.split(',')[1]));
  };
  await page.waitForFunction(
    () => document.querySelector('iframe')?.contentWindow.reader?.view?.lastLocation?.cfi,
  );
  await ai();
  await page.evaluate(() => {
    window.drawn = [];
    const original = CanvasRenderingContext2D.prototype.fillText;
    CanvasRenderingContext2D.prototype.fillText = function (text, ...args) {
      window.drawn.push(text);
      return original.call(this, text, ...args);
    };
  });
  const first = await location();
  const preview = await capture();
  await snap('epub-mobile');
  const drawn = await page.evaluate(() => window.drawn.splice(0).join(''));
  assert(drawn.includes('海上明月') && first.text.includes(drawn), 'only on-page text');
  await button('放弃').click();
  assert.equal(await page.locator('.anx-chat-add[open]').count(), 0);
  assert.equal(await selected.count(), 0);
  assert.equal(hits.length, 0);
  assert.deepEqual(first, await location());
  assert.equal(await capture(), preview);
  await button('用作附图').click();
  assert.equal(await page.locator('.anx-chat-add[open]').count(), 0);
  assert.equal(await selected.getAttribute('src'), preview);
  await capture();
  await page.keyboard.press('Escape');
  await dialog.waitFor({ state: 'hidden' });
  assert.equal(await page.locator('.anx-chat-add[open]').count(), 0);
  assert.equal(await selected.getAttribute('src'), preview);
  assert.equal(hits.length, 0);
  await button('移除附图').click();
  assert.equal(await selected.count(), 0);
  console.log(
    'PASS mobile preview only visible Chinese EPUB range, discard, confirm, Escape, remove, no request or position change',
  );
  await page.setViewportSize({ width: 1280, height: 800 });
  await delay(1800);
  const before = await location();
  await page.getByTitle('下一页 (→)', { exact: true }).click();
  await wait(async () => (await location()).cfi !== before.cfi);
  await delay(1900);
  const second = await location();
  await page.evaluate(() => (window.drawn = []));
  const afterTurn = await capture();
  await snap('epub-next');
  const nextDrawn = await page.evaluate(() => window.drawn.join(''));
  assert(second.text.includes(nextDrawn) && nextDrawn.length > 80);
  assert.notEqual(afterTurn, preview);
  assert.deepEqual(second, await location());
  await button('用作附图').click();
  assert.equal(hits.length, 0);
  await send(afterTurn);
  console.log('PASS paginated EPUB next page excludes earlier text and sends preview bytes only on Send');
  await button('关闭书内 AI 对话').click();
  await page.getByTitle('排版与主题').click();
  await button('滚动').click();
  await page.getByLabel('关闭排版').click();
  await wait(() => frame.evaluate((f) => f.contentWindow.reader.view.renderer.scrolled));
  await delay(1500);
  await ai();
  const prior = await location();
  const scroll = () =>
    frame.evaluate((f) => {
      const scroller = f.contentWindow.reader.view.renderer.shadowRoot.getElementById('container');
      const before = scroller.scrollTop;
      // This scroll runs below the open AI panel. Supply the wheel intent
      // tracked by the reading frame so passive reflows remain write-free.
      const doc = f.contentWindow.reader.view.renderer.getContents()[0].doc;
      doc.dispatchEvent(new doc.defaultView.WheelEvent('wheel', { deltaY: 560, bubbles: true }));
      scroller.scrollBy(0, 560);
      return [before, scroller.scrollTop, scroller.scrollHeight];
    });
  // Compare numbered lines to independent browser geometry. Progress CFIs
  // are intentionally debounced and are not a reliable viewport oracle.
  const checkLines = async (text) => {
    const expected = await frame.evaluate((f) => {
      const v = f.contentWindow.reader.view,
        d = v.renderer.getContents()[0].doc;
      const child = d.defaultView.frameElement.getBoundingClientRect();
      const bounds = v.renderer.readingBounds;
      const node = d.querySelector('p').firstChild;
      const range = d.createRange();
      const all = [],
        full = [];
      for (const match of node.data.matchAll(/\d{4}/g)) {
        range.setStart(node, match.index);
        range.setEnd(node, match.index + 4);
        const box = range.getBoundingClientRect();
        const top = box.top + child.top,
          bottom = box.bottom + child.top;
        if (top < bounds.bottom && bottom > bounds.top) all.push(match[0]);
        if (top >= bounds.top && bottom <= bounds.bottom) full.push(match[0]);
      }
      return { all, full };
    });
    const lines = text.match(/\d{4}/g) ?? [];
    console.log('visible', expected.all, 'drawn', lines);
    assert(expected.full.length > 5);
    assert(lines.every((line) => expected.all.includes(line)));
    assert(expected.full.every((line) => lines.includes(line)));
  };
  const [offset, newOffset, height] = await scroll();
  console.log('scroll', offset, newOffset, height);
  assert(newOffset > offset);
  // A single wheel step may precede the progress callback. The image
  // should still reflect the new viewport, not the last stored location.
  await wait(async () => (await location()).cfi !== prior.cfi, 3000);
  const firstScroll = await location();
  await wait(async () => (await read('books/' + encodeURIComponent(epubKey))).lastReadPosition === firstScroll.cfi, 6000);
  console.log('PASS the first isolated scroll after reflow updates the visible CFI and reaches the cloud');
  await page.evaluate(() => (window.drawn = []));
  await capture();
  const afterWheel = await page.evaluate(() => window.drawn.join(''));
  assert(afterWheel.length > 150 && !prior.text.includes(afterWheel));
  await checkLines(afterWheel);
  await button('放弃').click();
  await scroll();
  await wait(async () => (await location()).cfi !== firstScroll.cfi, 7000);
  await delay(1500);
  const scrolled = await location();
  await page.evaluate(() => (window.drawn = []));
  await capture();
  await snap('epub-scroll');
  const scrolledDrawn = await page.evaluate(() => window.drawn.join(''));
  await checkLines(scrolledDrawn);
  await button('放弃').click();
  assert.deepEqual(scrolled, await location());
  console.log('PASS scroll mode captures only the current range and preserves scrolling position');
  await frame.evaluate(async (f) => {
    const v = f.contentWindow.reader.view,
      d = v.renderer.getContents()[0].doc;
    const r = v.lastLocation.range;
    const el = r.startContainer.parentElement;
    const marker = d.createElement('span');
    marker.textContent = 'SECRET-CANARY';
    marker.style.cssText =
      'opacity:0;position:absolute;left:2px;top:' +
      (v.renderer.readingBounds.top - d.defaultView.frameElement.getBoundingClientRect().top + 80) +
      'px';
    el.insertBefore(marker, el.firstChild);
    const img = d.createElement('img');
    img.src =
      'data:image/png;base64,iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR4nGNgYGD4DwABBAEAX+XDSwAAAABJRU5ErkJggg==';
    img.style.cssText =
      'position:absolute;width:18px;height:18px;left:2px;top:' +
      (v.renderer.readingBounds.top - d.defaultView.frameElement.getBoundingClientRect().top + 20) +
      'px;z-index:9999';
    d.body.append(img);
    await img.decode();
  });
  await page.evaluate(() => {
    window.drawn = [];
    window.pictures = 0;
    const original = CanvasRenderingContext2D.prototype.drawImage;
    CanvasRenderingContext2D.prototype.drawImage = function (image, ...args) {
      if (image.localName === 'img') window.pictures++;
      return original.call(this, image, ...args);
    };
  });
  await delay(350);
  await capture();
  assert.equal(await page.evaluate(() => window.pictures), 1);
  assert(!(await page.evaluate(() => window.drawn.join('').includes('SECRET-CANARY'))));
  await button('放弃').click();
  console.log('PASS embedded image, hidden elements excluded');
  await open(key);
  const jump = page.getByLabel('跳转页码');
  await page.locator('[data-pdf-page] canvas').first().waitFor();
  await ai();
  const page1 = await capture();
  await dialog.getByText(/PDF 第 1 页整页原图/).waitFor();
  await button('用作附图').click();
  const gotoPage = async (n) => {
    await jump.fill(String(n));
    await jump.press('Enter');
    await page
      .locator('[data-pdf-page="' + n + '"] canvas')
      .first()
      .waitFor();
    await delay(500);
  };
  await gotoPage(3);
  const page3 = await capture();
  assert.notEqual(page1, page3);
  await dialog.getByText(/PDF 第 3 页整页原图/).waitFor();
  await snap('pdf-third');
  await button('放弃').click();
  assert.equal(await selected.getAttribute('src'), page1);
  assert.equal(await capture(), page3);
  await dialog.getByRole('button', { name: '替换附图', exact: true }).click();
  assert.equal(await selected.getAttribute('src'), page3);
  assert.equal(hits.length, 1);
  await send(page3, '');
  assert(!JSON.stringify(hits.at(-1)).includes(page1.split(',')[1]));
  console.log(
    'PASS PDF first page and scan-only page differ, discard preserves draft, replace and send selected original alone without typing',
  );
  await page.setViewportSize({ width: 390, height: 800 });
  await delay(600);
  assert.equal(await capture(), page3);
  await snap('pdf-mobile');
  await button('放弃').click();
  const { checkBookSessions } = await import('./cloud_browser_book_sessions.mjs');
  await checkBookSessions({ page, api, read, headers, key, epubKey, wait, snap, open, ai, hits });
  // A direct link deliberately opens a real conversation. Every new visit via
  // the primary navigation starts free of that link, including a second click.
  const historyId = 'local-epub-extra';
  const historyRow = page.locator('[data-chat-session="' + historyId + '"]');
  const currentChat = page.locator('.anx-conversation-heading .anx-chat-title');
  const visibleHistory = async () => (await read('ai/sessions')).sessions;
  const beforeHistory = await visibleHistory();
  const priorMessages = beforeHistory.find((s) => s.id === historyId).messages;
  const callCount = hits.length;
  await page.setViewportSize({ width: 1280, height: 840 });
  await page.goto(url + 'ai?session=' + historyId);
  for (const [tabName, route] of [['统计', 'statistics'], ['书架', ''], ['AI 会话', 'ai']]) {
    await currentChat.filter({ hasText: '另一场讨论' }).waitFor();
    await page.locator('[data-chat-row]').first().waitFor();
    await tab(tabName);
    await page.waitForURL(url + route);
    if (tabName !== 'AI 会话') await tab('AI 会话');
    await page.waitForURL(url + 'ai');
    await currentChat.filter({ hasText: '新会话' }).waitFor();
    assert.equal(await page.locator('[data-chat-row]').count(), 0);
    assert.equal(await page.getByTestId('ai-book-select').inputValue(), '');
    assert.equal(await page.getByTestId('ai-scope-select').inputValue(), 'general');
    assert.equal((await visibleHistory()).length, beforeHistory.length);
    if (tabName !== 'AI 会话') await historyRow.locator('.anx-history-title').click();
  }
  console.log('PASS primary navigation from statistics, shelf and AI itself always opens a new global conversation without writing empty history');
  const menu = page.getByRole('dialog', { name: '更多操作' });
  await historyRow.locator('.anx-history-more').click();
  await menu.waitFor();
  await snap('history-more-wide');
  await menu.getByRole('button', { name: '归档', exact: true }).click();
  const undoArchive = page.getByRole('status').filter({ hasText: '会话已归档' }).getByRole('button', { name: '撤销' });
  await undoArchive.waitFor();
  assert(!(await visibleHistory()).some((s) => s.id === historyId));
  await undoArchive.click();
  await historyRow.waitFor();
  await wait(async () => (await visibleHistory()).some((s) => s.id === historyId));
  assert.deepEqual((await visibleHistory()).find((s) => s.id === historyId).messages, priorMessages);
  assert.equal(page.url(), url + 'ai');
  assert.equal(await page.locator('[data-chat-row]').count(), 0);
  assert.equal(hits.length, callCount);
  await page.setViewportSize({ width: 320, height: 640 });
  await button('会话列表').click();
  await historyRow.locator('.anx-history-more').click();
  await menu.waitFor();
  await snap('history-more-narrow');
  await page.keyboard.press('Escape');
  await menu.waitFor({ state: 'hidden' });
  await page.setViewportSize({ width: 390, height: 800 });
  console.log('PASS desktop and narrow history menus, archive and undo preserve transcript and leave the current conversation alone');
  const { checkModelHistory } = await import('./cloud_browser_model_history.mjs');
  await checkModelHistory({ page, browser, password, url, api, read, headers, epubKey, wait, snap, open, ai, hits });
  assert.deepEqual(errors, []);
  console.log('PASS mobile PDF matches desktop, no external traffic, no uncaught errors');
} catch (e) {
  if (page) {
    console.error((await page.locator('body').innerText()).slice(0, 600));
    await page.screenshot({ path: output + '/error.png' }).catch(() => {});
  }
  throw e;
} finally {
  await browser?.close();
  if (server?.exitCode === null) {
    process.kill(-server.pid, 'SIGTERM');
    const exited = once(server, 'exit');
    await Promise.race([exited, delay(3000)]);
    if (server.exitCode === null && server.signalCode === null) {
      process.kill(-server.pid, 'SIGKILL');
      await exited;
    }
  }
  upstream?.closeAllConnections();
  upstream?.close();
  await vite?.close();
  await fs.rm(dir, { recursive: true, force: true });
}

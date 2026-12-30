// Driven by the isolated Flutter peers in cloud_sync_test.dart.
import { pinPdfToolbar, pdfTool } from './cloud_browser_pdf_tools.mjs';
import assert from 'node:assert/strict';
import { mkdir } from 'node:fs/promises';
import { resolve } from 'node:path';
import { setTimeout as delay } from 'node:timers/promises';
import { createServer } from '../web_client/node_modules/vite/dist/node/index.js';

const { ANX_SYNTHETIC_PORT: port, ANX_SYNTHETIC_PW: password, EVIDENCE: output } = process.env;
assert(/^\d+$/.test(port) && password);
const target = 'http://127.0.0.1:' + port;
const engine = process.env.ENGINE === 'webkit' ? 'webkit' : 'chromium';
const playwright = await import(process.env.PLAYWRIGHT || 'playwright-core');
const server = await createServer({
  root: resolve('web_client'),
  server: { host: '127.0.0.1', port: 0, proxy: { '/api': { target } }, hmr: false, watch: null },
  logLevel: 'error',
});
let browser;
try {
  await server.listen();
  const origin = 'http://127.0.0.1:' + server.httpServer.address().port;
  browser = await (playwright.default ?? playwright)[engine].launch({
    executablePath: process.env.CHROME,
    args: engine === 'webkit' ? [] : ['--disable-gpu', '--no-sandbox'],
  });
  const page = await browser.newPage({ viewport: { width: 390, height: 844 }, reducedMotion: 'reduce' });
  page.setDefaultTimeout(16000);
  const deletes = [];
  page.on('request', (req) => {
    if (req.method() === 'DELETE' && req.url().includes('/api/notes/')) deletes.push(req.url());
  });
  await page.route('**/*', (route) => {
    const url = new URL(route.request().url());
    return url.origin === origin || url.protocol === 'blob:' || url.protocol === 'data:'
      ? route.continue()
      : route.abort();
  });
  const shot = async (name) => {
    if (!output) return;
    await mkdir(output, { recursive: true });
    await page.screenshot({ path: resolve(output, name + '.png') });
  };
  const title = (name) => page.getByTitle(name, { exact: true });
  const notes = (key) =>
    page.evaluate(async (key) => {
      const { api } = await import('/src/api/client.ts');
      return (await api.listBookNotes(key)).notes.filter((n) => n.type === 'bookmark' && !n.isDeleted);
    }, key);
  async function saved(key, predicate) {
    for (let i = 0; i < 70; i++) {
      const row = (await notes(key)).find(predicate);
      if (row) return row;
      await delay(120);
    }
    throw Error('missing bookmark ' + JSON.stringify(await notes(key)));
  }
  await page.goto(origin);
  await page.locator('input[type=password]').fill(password);
  await page.locator('button[type=submit]').click();
  // A populated shelf can place a new title outside the virtualized viewport.
  // Search as a reader would, then wait for the real, accessible book button.
  await page.getByPlaceholder('搜书名或作者…').fill('Bookmark EPUB');
  await page.getByRole('button', { name: '打开Bookmark EPUB', exact: true }).first().waitFor();
  const [epub, pdf] = await page.evaluate(async () => {
    const { api } = await import('/src/api/client.ts');
    const { books } = await api.listBooks();
    return ['EPUB', 'PDF'].map((format) => books.find((book) => book.title === 'Bookmark ' + format).bookKey);
  });
  await page.goto(origin + '/read/' + encodeURIComponent(epub));
  await page.waitForFunction(
    () => document.querySelector('iframe')?.contentWindow.reader?.view?.lastLocation?.cfi,
  );
  await title('目录与书签').click();
  await page.getByRole('button', { name: /书签 \(2\)/ }).click();
  await page.getByText('25.00%', { exact: true }).waitFor();
  await page.getByText('—', { exact: true }).first().waitFor();
  await shot('native-epub');
  await page.getByText('上次原生书签').click();
  await delay(500);
  await title('目录与书签').click();
  await page.getByText('Second', { exact: true }).first().click();
  await page.waitForFunction(() =>
    document.querySelector('iframe').contentWindow.reader.view.lastLocation.cfi.startsWith('epubcfi(/6/4!'),
  );
  await delay(500);
  const position = await page.locator('iframe').evaluate((f) => {
    const { cfi, fraction } = f.contentWindow.reader.view.lastLocation;
    return { cfi, fraction };
  });
  assert(position.fraction > 0.4 && position.fraction < 1);
  await title('更多阅读操作').click();
  await page.getByRole('dialog', { name: '更多' }).getByRole('button', { name: '添加书签', exact: true }).click();
  const created = await saved(epub, (n) => n.cfi === position.cfi);
  assert.equal(+created.color, position.fraction);
  assert.equal((await notes(epub)).find((n) => n.content === '无法还原的旧书签').color, '66CCFF');
  await title('目录与书签').click();
  await delay(600);
  assert.equal(deletes.length, 0, 'a successful bookmark receipt is not a request to delete it');
  await page.getByRole('button', { name: /书签 \(3\)/ }).click();
  // The reader footer may show this exact percentage at the same time.
  await page
    .getByRole('button', { name: /^Second / })
    .getByText((position.fraction * 100).toFixed(2) + '%', { exact: true })
    .waitFor();
  await shot('web-epub');
  assert.equal(deletes.length, 0);

  console.log(
    'PASS',
    engine,
    browser.version(),
    'EPUB read native .25, kept unknown, saved exact fraction and CFI',
    position,
  );
  // The other device adds a second bookmark on this same visible page.
  // Removing it makes Foliate emit a callback for the current page's first
  // bookmark. The first client must not echo any DELETE or remove its own.
  const other = await browser.newContext();
  const logged = await other.request.post(origin + '/api/auth/login', {
    headers: { Origin: origin, 'X-Anx-Client': 'web' },
    data: { password, mode: 'web' },
  });
  assert(logged.ok(), await logged.text());
  const peer = await page.evaluate(async () => {
    const { api } = await import('/src/api/client.ts');
    const { libraryId, generation } = await api.me();
    const w = document.querySelector('iframe').contentWindow;
    const view = w.reader.view;
    const { doc, index } = view.renderer.getContents().find(({ index }) => index === 1);
    const range = doc.createRange();
    range.setStart(doc.querySelector('p').firstChild, 8);
    range.collapse(true);
    const cfi = view.getCFI(index, range);
    if ((await w.__anxBookmark([cfi])) !== cfi) throw Error('anchor is outside the page');
    window.echoedDeletes = 0;
    window.addEventListener('message', (e) => {
      if (e.source === w && e.data?.name === 'handleBookmark' && e.data?.data?.remove) window.echoedDeletes++;
    });
    return { libraryId, generation, cfi };
  });
  assert.notEqual(peer.cfi, created.cfi);
  const headers = {
    'X-Anx-Client': 'web',
    Origin: origin,
    'X-Anx-Library': peer.libraryId,
    'X-Anx-Generation': peer.generation,
  };
  const posted = await other.request.post(origin + '/api/books/' + encodeURIComponent(epub) + '/notes', {
    headers,
    data: {
      type: 'bookmark',
      cfi: peer.cfi,
      content: '同页另一枚',
      chapter: 'Second',
      color: String(position.fraction),
    },
  });
  assert(posted.ok(), await posted.text());
  const extra = await posted.json();
  await page.getByText('同页另一枚', { exact: true }).waitFor();
  await shot('same-page');
  const removed = await other.request.delete(origin + '/api/notes/' + encodeURIComponent(extra.noteKey), {
    headers: { ...headers, 'X-Anx-Base-Seq': String(extra.serverSeq) },
    data: {},
  });
  assert(removed.ok(), await removed.text());
  await page.getByText('同页另一枚', { exact: true }).waitFor({ state: 'hidden' });
  await page.waitForFunction(
    ([own, removed]) => {
      const f = document.querySelector('iframe').contentWindow;
      const anchors = [...f.reader.annotations.values()]
        .flat()
        .filter((a) => a.type === 'bookmark')
        .map((a) => a.value);
      return anchors.includes(own) && !anchors.includes(removed);
    },
    [created.cfi, extra.cfi],
  );
  await delay(400);
  const remaining = await notes(epub);
  assert.equal(remaining.length, 3);
  assert(remaining.some((n) => n.noteKey === created.noteKey));
  assert.equal(await page.evaluate(() => window.echoedDeletes), 0);
  assert.deepEqual(deletes, []);
  await other.close();
  console.log(
    'PASS remote same-page deletion removed only its target, no host delete callback or HTTP DELETE',
  );
  // Replay Flutter's generated JavaScript outside the Web frame's message
  // dispatcher. Record bridge events locally so the original bug is harmless.
  const nativeCommands = JSON.parse(process.env.ANX_BOOKMARK_COMMANDS);
  const native = await page.locator('iframe').evaluate((frame, commands) => {
    const w = frame.contentWindow;
    const bridge = w.flutter_inappwebview;
    const original = bridge.callHandler;
    const calls = [];
    const capture = (name, data) => calls.push({ name, data });
    bridge.callHandler = capture;
    try {
      const marks = () => [...w.reader.annotations.values()].flat();
      w.eval(commands.add);
      const nearby = marks().find((n) => n.id === 91);
      w.addAnnotation({ ...nearby, id: 92, type: 'highlight', color: '#EEEE77' });
      w.reader.reportLocation();
      calls.length = 0;
      w.removeAnnotation(nearby.value, nearby.id, 'bookmark');
      const oldDelete = calls.find((e) => e.name === 'handleBookmark')?.data?.detail?.cfi;
      w.eval(commands.add);
      w.reader.reportLocation();
      calls.length = 0;
      w.eval(commands.remove);
      return {
        oldDelete,
        calls,
        targetGone: !marks().some((n) => n.id === 91),
        highlight: marks().some((n) => n.id === 92 && n.type === 'highlight' && n.value === nearby.value),
        restored: bridge.callHandler === capture,
      };
    } finally {
      bridge.callHandler = original;
    }
  }, nativeCommands);
  assert.equal(native.oldDelete, created.cfi, 'old removal incorrectly requested deletion of another CFI');
  assert(native.targetGone && native.highlight && native.restored);
  assert.deepEqual(native.calls.map((e) => e.name), ['onBookmarkRendered']);
  assert.equal(native.calls[0].data.cfi, created.cfi);
  assert.equal(native.calls[0].data.exists, true);
  console.log('PASS Flutter commands prevented the reproduced second delete, kept same-anchor highlight and visible bookmark, no progress callback');

  // The host-side guard must leave the genuine pull-down commit enabled.
  await page.getByRole('button', { name: '关闭目录与书签' }).click();
  await title('下一页 (→)').click();
  await page.waitForFunction((cfi) => {
    const current = document.querySelector('iframe').contentWindow.reader.view.lastLocation.cfi;
    return current && current !== cfi;
  }, position.cfi);
  await delay(450);
  const next = await page.locator('iframe').evaluate((f) => f.contentWindow.reader.view.lastLocation.cfi);
  await title('更多阅读操作').click();
  await page.getByRole('dialog', { name: '更多' }).getByRole('button', { name: '添加书签', exact: true }).click();
  const temp = await saved(epub, (n) => n.cfi === next);
  await page.waitForFunction((cfi) => {
    const r = document.querySelector('iframe').contentWindow.reader;
    return [...r.annotations.values()].flat().some((n) => n.type === 'bookmark' && n.value === cfi);
  }, next);
  await delay(400);
  await page.locator('iframe').evaluate((f) => f.contentWindow.reader.handleBookmark(true));
  await page.waitForFunction(() => window.echoedDeletes === 1);
  await delay(500);
  assert.equal((await notes(epub)).length, 3);
  assert.equal(deletes.length, 1);
  assert(deletes[0].endsWith('/api/notes/' + encodeURIComponent(temp.noteKey)));
  assert.equal(await page.evaluate(() => window.echoedDeletes), 1);
  console.log('PASS deliberate Foliate pull-down commit deleted only the temporary bookmark once');
  await page.goto(origin + '/read/' + encodeURIComponent(pdf));
  await page.locator('[data-pdf-page="1"] canvas').waitFor();
  await pinPdfToolbar(page);
  await title('更多阅读操作').click();
  await page.getByRole('button', { name: '移除书签', exact: true }).waitFor();
  await page.keyboard.press('Escape');
  await pdfTool(page, '笔记与批注');
  await page
    .getByText(/书签.*33\.33%/)
    .first()
    .waitFor();
  const fix = page.getByRole('button', { name: /按原页恢复书签进度为 100\.00%/ });
  await fix.waitFor();
  assert.equal((await notes(pdf)).find((n) => n.cfi === 'epubcfi(/6/6)').color, '66CCFF');
  await shot('native-pdf');
  await fix.click();
  await saved(pdf, (n) => n.cfi === 'epubcfi(/6/6)' && +n.color === 1);
  // At phone width the sheet deliberately makes the book and its toolbar
  // inert. Use the actual close action, then verify the toolbar is usable.
  assert(await page.locator('[data-pdf-viewport]').evaluate((node) => !!node.closest('[inert]')));
  await page.getByRole('button', { name: '关闭 PDF 面板', exact: true }).click();
  const jump = page.getByLabel('跳转页码');
  await jump.fill('2');
  await jump.press('Enter');
  await page.locator('[data-pdf-page="2"] canvas').waitFor();
  await title('更多阅读操作').click();
  await page.getByRole('button', { name: '添加书签', exact: true }).click();
  await saved(pdf, (n) => n.cfi === 'epubcfi(/6/4)' && +n.color === 2 / 3);
  await pdfTool(page, '笔记与批注');
  await page
    .getByText(/书签.*66\.67%/)
    .first()
    .waitFor();
  await shot('web-pdf');
  console.log('PASS native PDF 1/3, manually recovered exact 3/3, web saved 2/3');
  console.log('BOOKMARK_RESULT=' + JSON.stringify(position));
} finally {
  await browser?.close();
  await server.close();
}

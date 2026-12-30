// Focused Web 2.1.5 toolbar and current-page bookmark regression.
import assert from 'node:assert/strict';
import { revealReaderToolbar } from './cloud_browser_reader_tools.mjs';
import { mkdir } from 'node:fs/promises';
import { resolve } from 'node:path';
import { setTimeout as delay } from 'node:timers/promises';
import { createServer } from '../web_client/node_modules/vite/dist/node/index.js';
import { epub } from './cloud_browser_epub_fixture.mjs';

const pw = await import(process.env.PLAYWRIGHT || 'playwright-core');
const engine = process.env.ENGINE === 'webkit' ? 'webkit' : 'chromium';
const browserType = (pw.default ?? pw)[engine];
const out = process.env.EVIDENCE && resolve(process.env.EVIDENCE);
if (out) await mkdir(out, { recursive: true });
const books = [{ title: '临时顶栏样本', author: '合成作者', bookKey: 'main', format: 'epub', fileSha256: 'header-fixture', filePath: 'main.epub', hasFile: true, lastReadPosition: '', readingPercentage: 0, progressUpdateTimeIso: new Date(0).toISOString() }];
const notes = [];
let seq = 0;
let failNextNoteWrite = false;
const server = await createServer({
  root: resolve(process.env.REFERENCE_WEB_ROOT || 'web_client'),
  ...(process.env.REFERENCE_CACHE ? { cacheDir: process.env.REFERENCE_CACHE } : {}),
  server: { host: '127.0.0.1', port: 0, hmr: false, proxy: { '/api': { bypass: () => false } } },
  logLevel: 'error',
});
let browser;
try {
  await server.listen();
  const origin = 'http://127.0.0.1:' + server.httpServer.address().port;
  browser = await browserType.launch({ executablePath: process.env.CHROME, args: engine === 'webkit' ? [] : ['--disable-gpu', '--no-sandbox'] });
  const page = await browser.newPage({ viewport: { width: 1280, height: 800 }, reducedMotion: 'reduce' });
  page.setDefaultTimeout(15000);
  page.on('pageerror', (e) => console.error('PAGE ERROR', e.stack || e.message));
  page.on('requestfailed', (r) => console.error('REQUEST FAILED', r.method(), new URL(r.url()).pathname, r.failure()?.errorText));
  page.on('response', (r) => { if (r.status() >= 400) console.error('HTTP', r.status(), new URL(r.url()).pathname); });
  const stateValues = {};
  let stateRevision = 0;
  const state = (route) => {
    const req = route.request();
    if (req.method() === 'GET') return route.fulfill({ json: { entries: stateValues, revision: stateRevision, full: true } });
    const { updates } = req.postDataJSON();
    for (const { key, value } of updates) { if (value === null) delete stateValues[key]; else stateValues[key] = value; }
    return route.fulfill({ json: { entries: Object.fromEntries(updates.map(({ key, value }) => [key, value])), baseRevision: stateRevision, revision: ++stateRevision } });
  };
  await page.route('**/*', (route) => {
    const req = route.request(), url = new URL(req.url()), path = url.pathname;
    if (url.origin !== origin) return route.abort();
    if (!path.startsWith('/api/')) return route.continue();
    if (path === '/api/web/state') return state(route);
    if (path.endsWith('.epub')) return route.fulfill({ contentType: 'application/epub+zip', body: epub });
    if (path === '/api/auth/me') return route.fulfill({ json: { deviceId: 'header-test', libraryId: 'demo', generation: '1' } });
    if (path === '/api/books') return route.fulfill({ json: { books } });
    if (path === '/api/notes') return route.fulfill({ json: { notes } });
    if (path === '/api/books/main') return route.fulfill({ json: books[0] });
    if (path === '/api/books/main/opened') return route.fulfill({ json: { lastReadAtIso: new Date().toISOString() } });
    if (path === '/api/books/main/reading-time') return route.fulfill({ json: { ok: true, seq: ++seq, totalReadingSeconds: 1 } });
    if (path === '/api/ai/sessions') return route.fulfill({ json: { sessions: [] } });
    if (path === '/api/services/config') return route.fulfill({ json: { revision: 1, ai: { activeProviderId: '', providers: [] }, translate: {}, tts: { engine: 'browser', baseUrl: '', model: '', voice: '', speed: 1 } } });
    if (path === '/api/books/main/notes') {
      if (req.method() === 'GET') return route.fulfill({ json: { notes: notes.filter((n) => n.bookKey === 'main') } });
      if (failNextNoteWrite) { failNextNoteWrite = false; return route.fulfill({ status: 409, json: { error: 'synthetic write failure' } }); }
      const data = req.postDataJSON();
      if (data.type === 'bookmark') {
        const n = { ...data, noteKey: 'bookmark-' + (++seq), bookKey: 'main', serverSeq: seq, createTimeIso: new Date().toISOString() };
        notes.push(n); return route.fulfill({ json: n });
      }
      return route.fulfill({ json: { ...data, noteKey: 'note-' + (++seq), bookKey: 'main', serverSeq: seq } });
    }
    if (path.startsWith('/api/notes/')) {
      const key = path.split('/').at(-1), n = notes.find((item) => item.noteKey === key);
      if (req.method() === 'DELETE') { if (n) notes.splice(notes.indexOf(n), 1); return route.fulfill({ json: { ok: true, noteKey: key, seq: ++seq } }); }
      return route.fulfill({ status: 404, json: { error: 'missing note' } });
    }
    return route.fulfill({ json: { payload: {}, values: {}, conflicts: [], items: [], notes: [], themes: [], groups: [], tags: [], books: [] } });
  });
  const shot = async (name) => { if (out) await page.screenshot({ path: resolve(out, name + '.png') }); };
  const title = (name) => page.getByTitle(name, { exact: true });
  const handle = page.locator('.reader-toolbar-handle');
  const ready = async () => {
    await page.waitForFunction(() => document.querySelector('iframe')?.contentWindow.reader?.view?.lastLocation?.cfi);
    if (!process.env.BASELINE_ONLY) await revealReaderToolbar(page);
  };
  await page.goto(origin + '/read/main');
  await ready();
  const expected = ['并排阅读', '双语翻译与平行对照', '聚焦阅读', '书内搜索', '书内 AI 对话', '笔记与想法', 'TTS 语音朗读', '排版与主题', '目录与书签', '更多阅读操作'];
  const actions = page.locator('.anx-reader-actions > button');
  const actual = await actions.evaluateAll((items) => items.map((b) => b.title));
  console.log('toolbar titles:', JSON.stringify(actual));
  await shot('01-toolbar-wide');
  if (process.env.BASELINE_ONLY === '1') {
    console.log('BASELINE_ONLY captured before any interaction');
    await browser.close();
    await server.close();
    process.exit(0);
  }
  assert.deepEqual(actual, expected);
  assert.equal(await handle.count(), 0);
  // Tab through the controls and compare focus order to the rendered DOM order.
  await actions.first().focus();
  const tabOrder = [await page.evaluate(() => document.activeElement?.getAttribute('title'))];
  for (let i = 0; i < 9; i++) { await page.keyboard.press('Tab'); tabOrder.push(await page.evaluate(() => document.activeElement?.getAttribute('title'))); }
  assert.deepEqual(tabOrder, expected);
  // Use real mouse clicks on each of the ten controls. Close transient panels between clicks.
  for (const name of expected.slice(0, 9)) {
    console.log('click toolbar:', name);
    const button = title(name); const box = await button.boundingBox(); assert(box, name + ' is offscreen');
    await page.mouse.click(box.x + box.width / 2, box.y + box.height / 2);
    await delay(120);
    if (name === '并排阅读') await page.keyboard.press('Escape');
    else if (name === '双语翻译与平行对照') await page.keyboard.press('Escape');
    else if (name === 'TTS 语音朗读') await page.keyboard.press('Escape');
    else if (['书内搜索', '书内 AI 对话', '笔记与想法', '排版与主题', '目录与书签'].includes(name)) await page.keyboard.press('Escape');
    if (!(await title('更多阅读操作').isVisible().catch(() => false))) {
      await revealReaderToolbar(page);
      await title('更多阅读操作').waitFor({ state: 'visible' });
    }
  }
  const more = title('更多阅读操作'); const moreBox = await more.boundingBox(); assert(moreBox);
  await page.mouse.click(moreBox.x + moreBox.width / 2, moreBox.y + moreBox.height / 2);
  const dialog = page.getByRole('dialog', { name: '更多' }); await dialog.waitFor();
  await shot('02-more-wide');
  const readerBoxBefore = await page.locator('iframe').boundingBox();
  assert.equal(await more.getAttribute('aria-expanded'), 'true');
  const currentCfi = await page.locator('iframe').evaluate((f) => f.contentWindow.reader.view.lastLocation.cfi);
  failNextNoteWrite = true;
  await dialog.getByRole('button', { name: '添加书签', exact: true }).click();
  await dialog.waitFor({ state: 'hidden' });
  await page.getByRole('alert').getByText(/未能.*书签/).waitFor();
  await shot('02a-bookmark-failure');
  assert.equal(notes.filter((n) => n.type === 'bookmark' && !n.isDeleted).length, 0);
  await title('更多阅读操作').click();
  await page.getByRole('dialog', { name: '更多' }).getByRole('button', { name: '添加书签', exact: true }).click();
  await page.waitForFunction(() => document.querySelector('iframe')?.contentWindow.reader?.annotations && [...document.querySelector('iframe').contentWindow.reader.annotations.values()].flat().some((n) => n.type === 'bookmark'));
  assert(notes.some((n) => n.type === 'bookmark' && n.cfi === currentCfi));
  await title('目录与书签').click();
  await page.getByRole('button', { name: /^书签 \(/ }).click();
  const cfiBeforeJump = await page.locator('iframe').evaluate((f) => f.contentWindow.reader.view.lastLocation.cfi);
  await title('下一页 (→)').click();
  await page.waitForFunction((cfi) => document.querySelector('iframe').contentWindow.reader.view.lastLocation.cfi !== cfi, cfiBeforeJump);
  const bookmarkRow = page.getByRole('button').filter({ hasText: /First/ }).last();
  await bookmarkRow.click();
  await page.waitForFunction((cfi) => document.querySelector('iframe').contentWindow.reader.view.lastLocation.cfi === cfi, cfiBeforeJump);
  await shot('03-bookmark-added-jumped');
  await shot('03-bookmark-added');
  await page.reload(); await ready();
  assert(notes.some((n) => n.type === 'bookmark' && n.cfi === currentCfi));
  await title('目录与书签').click();
  const entry = page.getByRole('button').filter({ hasText: /临时顶栏样本|First/ });
  if (await entry.count()) await entry.first().click();
  await title('更多阅读操作').click();
  await page.getByRole('dialog', { name: '更多' }).getByRole('button', { name: '移除书签', exact: true }).click();
  await page.waitForFunction(() => ![...document.querySelector('iframe').contentWindow.reader.annotations.values()].flat().some((n) => n.type === 'bookmark'));
  assert.equal(notes.filter((n) => n.type === 'bookmark' && !n.isDeleted).length, 0);
  await page.reload(); await ready();
  assert.equal(notes.filter((n) => n.type === 'bookmark' && !n.isDeleted).length, 0);
  await title('目录与书签').click();
  await page.getByRole('button', { name: /^目录 \(/ }).click();
  await page.getByText('Second', { exact: true }).click();
  await title('书内后退').waitFor();
  await shot('04-history-wide');
  await page.getByRole('button', { name: '关闭目录与书签', exact: true }).click();
  await page.setViewportSize({ width: 390, height: 844 });
  await delay(350);
  await revealReaderToolbar(page);
  const narrow = await actions.evaluateAll((items) => items.map((b) => { const r = b.getBoundingClientRect(); return { title: b.title, x: Math.round(r.x), right: Math.round(r.right), y: Math.round(r.y), bottom: Math.round(r.bottom) }; }));
  assert.equal(narrow.length, 10); assert(narrow.every((r) => r.x >= 0 && r.right <= 390));
  assert(narrow.every(r => r.right - r.x >= 44 && r.bottom - r.y >= 44));
  await shot('05-history-narrow');
  const narrowReaderBox = await page.locator('iframe').boundingBox();
  await title('更多阅读操作').click(); await page.getByRole('dialog', { name: '更多' }).waitFor();
  const readerBoxAfter = await page.locator('iframe').boundingBox();
  assert.deepEqual(readerBoxAfter, narrowReaderBox, 'opening More must not reflow the reading area');
  assert(readerBoxBefore && narrowReaderBox && readerBoxAfter);
  await shot('04-more-narrow');
  await page.keyboard.press('Escape');
  await page.getByRole('dialog', { name: '更多' }).waitFor({ state: 'hidden' });
  // A true disconnect suspends the entire cloud library. Check a warning
  // with the reader still open by simulating an unconfirmed save instead.
  await page.evaluate(() => window.dispatchEvent(new CustomEvent('anx:reading-outbox', { detail: 'storage' })));
  const warning = page.locator('.anx-reader-header [data-reading-alert="warning"]');
  await warning.waitFor();
  await title('书内后退').waitFor();
  const history = await title('书内后退').boundingBox();
  const alert = await warning.boundingBox();
  const controls = await actions.first().boundingBox();
  assert(history.x + history.width <= alert.x && alert.x + alert.width <= 390);
  assert(alert.y + alert.height <= controls.y);
  assert.deepEqual(await page.locator('iframe').boundingBox(), narrowReaderBox);
  await shot('06-history-warning-narrow');
  console.log('PASS warning and chapter history without reflow');
  console.log('PASS toolbar order, Tab order, ten mouse activations, bookmark add/failure/retry/list/reload/remove, 390px bounds');
} catch (error) {
  if (out && browser) {
    const pages = browser.contexts().flatMap((context) => context.pages());
    if (pages[0]) await pages[0].screenshot({ path: resolve(out, 'failed.png') }).catch(() => {});
  }
  throw error;
} finally {
  await browser?.close();
  await server.close();
}

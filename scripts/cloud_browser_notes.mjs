// Disposable browser and synthetic EPUB. All cloud calls are intercepted.
import assert from 'node:assert/strict';
import { resolve } from 'node:path';
import { epub } from './cloud_browser_epub_fixture.mjs';
import { createServer } from '../web_client/node_modules/vite/dist/node/index.js';

const { chromium } = await import(process.env.PLAYWRIGHT || 'playwright-core');
const book = {
  title: '合成划线',
  bookKey: 'test',
  format: 'epub',
  fileSha256: 'edition',
  filePath: 'test.epub',
  progressHlc: 'test-hlc',
  hasFile: true,
  lastReadPosition: 'epubcfi(/6/4!/4/2/1:120)',
  readingPercentage: 0.6,
  author: '合成作者',
  tagKeys: [],
  noteCount: 1,
  progressUpdateTimeIso: new Date(0).toISOString(),
};
const mark = {
  noteKey: 'mark',
  serverSeq: 37,
  bookKey: 'test',
  type: 'highlight',
  content: 'Line 0000',
  cfi: 'epubcfi(/6/2!/4/2,/1:2,/1:11)',
  chapter: 'First',
  color: '004400',
  readerNote: '已有想法',
  updateTimeIso: new Date().toISOString(),
};
const notes = [mark],
  writes = [],
  errors = [];
const dev = await createServer({
  root: resolve('web_client'),
  server: { host: '127.0.0.1', port: 0, hmr: false },
  logLevel: 'error',
});
let browser, failRefresh = false;
try {
  await dev.listen();
  const url = 'http://127.0.0.1:' + dev.httpServer.address().port;
  browser = await chromium.launch({
    executablePath: process.env.CHROME,
    args: ['--disable-gpu', '--no-sandbox'],
  });
  console.log('Chromium', browser.version());
  const page = await browser.newPage({ viewport: { width: 950, height: 720 } });
  page.setDefaultTimeout(10000);
  page.on('pageerror', (e) => {
    errors.push(e.message);
    console.error(e.message);
  });
  await page.addInitScript(() => {
    window.EventSource = class extends EventTarget {
      close() {}
    };
    Object.defineProperty(navigator, 'onLine', { get: () => !localStorage.getItem('simulateOffline') });
  });
  await page.route('**/*', (route) => {
    const req = route.request(),
      { origin, pathname } = new URL(req.url());
    if (origin !== url) return route.abort();
    if (!pathname.startsWith('/api/')) return route.continue();
    if (req.method() !== 'GET') {
      const body = req.postDataJSON();
      writes.push({ pathname, body, method: req.method(), base: req.headers()['x-anx-base-seq'] });
      if (pathname === '/api/books/test/notes') {
        failRefresh = true;
        const saved = {
          ...body, bookKey: 'test', noteKey: 'uploaded', serverSeq: 39, isThought: true,
          thoughtId: body.clientThoughtId, updateTimeIso: new Date().toISOString(),
        };
        notes.push(saved);
        return route.fulfill({ json: saved });
      }
      if (pathname === '/api/notes/mark') {
        Object.assign(mark, body, { serverSeq: 38 });
        return route.fulfill({ json: mark });
      }
      if (pathname.endsWith('/progress')) return route.fulfill({ json: { ...book, ...body } });
    }
    if (pathname === '/api/notes' && failRefresh) return route.fulfill({ status: 503, json: {} });
    if (pathname.endsWith('/test.epub'))
      return route.fulfill({ contentType: 'application/epub+zip', body: epub });
    if (pathname === '/api/auth/me')
      return route.fulfill({ json: { deviceId: 'device', libraryId: 'demo', generation: '1' } });
    if (pathname === '/api/books/test') return route.fulfill({ json: book });
    if (pathname === '/api/statistics/highlight') return route.fulfill({ json: { note: mark } });
    if (pathname === '/api/statistics')
      return route.fulfill({ json: { byBook: {}, byDate: {}, entries: [], totalSeconds: 0 } });
    return route.fulfill({
      json: {
        payload: {},
        values: {},
        conflicts: [],
        items: [],
        notes,
        themes: [],
        groups: [],
        tags: [],
        books: [book],
      },
    });
  });
  await page.goto(url + '/statistics');
  const label = page.getByRole('button', { name: book.title, exact: true });
  await label.click();
  const dialog = page.getByRole('dialog', { name: '出处预览' });
  await dialog.getByText(mark.content).waitFor();
  await dialog.getByLabel('关闭').click();
  assert.equal(page.url(), url + '/statistics');
  assert.equal(writes.length, 0);
  await label.click();
  await dialog.getByText('从这里继续读').click();
  const ready = () =>
    page.waitForFunction(
      () => document.querySelector('iframe')?.contentWindow.reader?.view?.lastLocation?.cfi,
    );
  await ready();
  assert.equal(new URL(page.url()).searchParams.get('sha'), book.fileSha256);
  assert.equal(new URL(page.url()).searchParams.get('cfi'), mark.cfi);
  await page.waitForTimeout(2100);
  assert.equal(writes.find((w) => w.pathname.endsWith('/progress'))?.body.lastReadPosition, mark.cfi);
  console.log(
    'PASS statistics preview and dismiss stay in place, explicit continue commits the selected EPUB position',
  );
  await page.evaluate(
    (m) =>
      document
        .querySelector('iframe')
        .contentWindow.flutter_inappwebview.callHandler('onSelectionEnd', {
          text: m.content,
          cfi: m.cfi,
          left: 0.15,
          bottom: 0.42,
        }),
    mark,
  );
  const updated = page.waitForResponse((r) => r.url().endsWith('/api/notes/mark'));
  await page.getByRole('button', { name: '更多', exact: true }).click();
  await page.getByRole('button', { name: '标记样式', exact: true }).click();
  await page.locator('[title^="高亮 ·"]').first().click();
  await updated;
  const put = writes.find((w) => w.pathname === '/api/notes/mark');
  assert.equal(put?.method, 'PUT');
  assert.equal(put.base, '37');
  assert.deepEqual(Object.keys(put.body).sort(), ['bookKey', 'color']);
  assert.notEqual(mark.color, '004400');
  assert.equal(mark.readerNote, '已有想法');
  console.log('PASS selecting a second color sends one versioned color-only update');
  const pending = () => page.evaluate(async () => (await import('/src/api/client.ts')).outbox.pending());
  const bookmark = page.getByTitle('添加/移除书签');
  const pressed = (value) =>
    page.waitForFunction(
      (val) => document.querySelector('[title="添加/移除书签"]')?.getAttribute('aria-pressed') === val,
      value,
    );
  await page.evaluate(() => {
    localStorage.setItem('simulateOffline', '1');
    window.dispatchEvent(new Event('offline'));
  });
  await bookmark.click();
  await pressed('true');
  assert.equal((await pending()).filter((w) => w.body?.type === 'bookmark').length, 1);
  await page.reload();
  await ready();
  await pressed('true');
  await bookmark.click();
  await pressed('false');
  assert.equal((await pending()).filter((w) => w.body?.type === 'bookmark' || w.kind === 'delete').length, 0);
  console.log(
    'PASS offline EPUB bookmark appears, survives reload with reads available, and cancels without network writes',
  );
  await page.evaluate(
    (m) =>
      document
        .querySelector('iframe')
        .contentWindow.flutter_inappwebview.callHandler('onSelectionEnd', {
          text: m.content,
          cfi: m.cfi,
          left: 0.15,
          bottom: 0.42,
        }),
    mark,
  );
  await page.getByText('写想法', { exact: true }).click();
  await page.locator('form textarea').fill('离线已发想法');
  await page.getByLabel('发送想法').click();
  await page.getByText('离线已发想法', { exact: true }).waitFor();
  assert.equal(await page.getByText('离线已发想法', { exact: true }).count(), 1);
  assert.equal((await pending()).filter((w) => w.body?.type === 'thought').length, 1);
  await page.goto(url + '/notes');
  await page.getByText('离线已发想法').waitFor();
  await page.getByText('已有想法').waitFor();
  await page.getByRole('button', { name: '导出', exact: true }).click();
  await page.getByText(/包含当前列表中 1 条待同步笔记/).waitFor();
  const downloading = page.waitForEvent('download');
  await page.getByTestId('notes-export-json').click();
  const stream = await (await downloading).createReadStream();
  let body = '';
  for await (const chunk of stream) body += chunk.toString('utf8');
  const entries = JSON.parse(body).notes;
  assert.equal(entries.filter((n) => n.readerNote === '离线已发想法').length, 1);
  assert.equal(entries.filter((n) => n.readerNote === '已有想法').length, 1);
  assert.equal(writes.filter((w) => w.pathname.endsWith('/notes') || w.method === 'DELETE').length, 0);
  assert.deepEqual(errors, []);
  console.log(
    'PASS notes center and JSON download include exactly one pending thought and one existing thought after reload',
  );
  const failed = page.waitForResponse(r => r.url().endsWith('/api/notes') && r.status() === 503);
  await page.evaluate(() => {
    localStorage.removeItem('simulateOffline');
    window.dispatchEvent(new Event('online'));
  });
  await failed;
  await page.getByTestId('note-card-uploaded').getByText('离线已发想法').waitFor();
  assert.equal((await pending()).filter(w => w.kind === 'notes').length, 0);
  assert.equal(await page.getByText('离线已发想法').count(), 1);
  assert.equal(writes.filter(w => w.pathname === '/api/books/test/notes').length, 1);
  assert.deepEqual(errors, []);
  console.log('PASS reconnect sends the thought once and keeps the receipt visible even when the next GET fails');
} finally {
  await browser?.close();
  await dev.close();
}

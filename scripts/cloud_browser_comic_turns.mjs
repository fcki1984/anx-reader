// Local-only synthetic comic browser regression for page replacement and timed turns.
import assert from 'node:assert/strict';
import { execFileSync } from 'node:child_process';
import { mkdir } from 'node:fs/promises';
import { resolve } from 'node:path';
import { setTimeout as delay } from 'node:timers/promises';
import { createServer } from '../web_client/node_modules/vite/dist/node/index.js';
const pw = await import(process.env.PLAYWRIGHT_CORE || 'playwright-core');
const engine = process.env.ENGINE === 'webkit' ? 'webkit' : 'chromium';
const browserType = (pw.default ?? pw)[engine];
const out = process.env.EVIDENCE && resolve(process.env.EVIDENCE);
if (out) await mkdir(out, { recursive: true });
const pngs = execFileSync('python3', [
  '-c',
  `
import struct,zlib

def crc(b): return zlib.crc32(b)&0xffffffff
def chunk(t,d): return struct.pack('>I',len(d))+t+d+struct.pack('>I',crc(t+d))
def png(i):
 w,h=320,480
 rows=b''.join(b'\\0'+bytes(((i*37)%255,(y//2)%255,(i*71)%255))*w for y in range(h))
 return b'\\x89PNG\\r\\n\\x1a\\n'+chunk(b'IHDR',struct.pack('>IIBBBBB',w,h,8,2,0,0,0))+chunk(b'IDAT',zlib.compress(rows))+chunk(b'IEND',b'')
import sys
for i in range(1,9):
 b=png(i); sys.stdout.buffer.write(struct.pack('>I',len(b))+b)
`,
]);
let cursor = 0;
const images = new Map();
for (let i = 1; i <= 8; i++) {
  const length = pngs.readUInt32BE(cursor);
  cursor += 4;
  images.set(i, pngs.subarray(cursor, cursor + length));
  cursor += length;
}
const book = {
  title: 'Synthetic Comic Pages',
  format: 'cbz',
  bookKey: 'comic-local',
  filePath: 'synthetic.cbz',
  fileSizeBytes: 1234,
  fileSha256: 'synthetic-edition',
  hasFile: true,
  lastReadPosition: '',
  readingPercentage: 0,
  progressUpdateTimeIso: new Date(0).toISOString(),
};
const values = { comicDefaultLayout: 'pair', comicDefaultMode: 'ltr', comicAutoFlipSeconds: 5 };
const bookPrefs = {};
let holdPages = new Set();
let failPages = new Set([8]);
const dev = await createServer({
  root: resolve('web_client'),
  server: { host: '127.0.0.1', port: 0, hmr: false },
  logLevel: 'error',
});
let browser;
const failures = [];
const requests = [];
try {
  await dev.listen();
  const origin = 'http://127.0.0.1:' + dev.httpServer.address().port;
  browser = await browserType.launch({
    executablePath: process.env.CHROME,
    args: engine === 'webkit' ? [] : ['--disable-gpu', '--no-sandbox'],
  });
  let page = await browser.newPage({ viewport: { width: 1280, height: 800 }, reducedMotion: 'reduce' });
  page.setDefaultTimeout(12000);
  page.on('pageerror', (e) => {
    failures.push(e.stack || e.message);
    console.error('PAGE', e.stack || e.message);
  });
  page.on('request', (r) => {
    if (new URL(r.url()).pathname.startsWith('/api/')) requests.push([r.method(), new URL(r.url()).pathname]);
  });
  page.on('console', (m) => {
    if (m.type() === 'error') console.error('CONSOLE', m.text());
  });
  page.on('response', (r) => {
    if (r.status() >= 400) console.error('HTTP', r.status(), new URL(r.url()).pathname);
  });
  await page.addInitScript(() => {
    window.EventSource = class extends EventTarget {
      constructor() {
        super();
        setTimeout(() => this.dispatchEvent(new Event('ready')), 5);
      }
      close() {}
    };
  });
  const routeRequest = async (route) => {
    const req = route.request(),
      u = new URL(req.url()),
      p = u.pathname;
    if (u.origin !== origin) {
      failures.push('external request ' + u.origin);
      return route.abort();
    }
    if (!p.startsWith('/api/')) return route.continue();
    if (p === '/api/auth/me')
      return route.fulfill({ json: { deviceId: 'comic-test', libraryId: 'comic-fixture', generation: '1' } });
    if (p === '/api/web/state') return route.fulfill({ json: { entries: {}, revision: 1, full: true } });
    if (p === '/api/books/comic-local') return route.fulfill({ json: book });
    if (p === '/api/books/comic-local/preferences') {
      if (req.method() === 'PATCH') Object.assign(bookPrefs, req.postDataJSON().patch);
      return route.fulfill({
        json: { verified: true, conflict: false, revision: 'synthetic-r1', values: { ...bookPrefs } },
      });
    }
    if (p === '/api/books') return route.fulfill({ json: { books: [book] } });
    if (p === '/api/comics/comic-local/manifest')
      return route.fulfill({ json: { bookKey: book.bookKey, pageCount: 8, pages: 8 } });
    const match = p.match(/^\/api\/comics\/comic-local\/page\/(\d+)$/);
    if (match) {
      const n = Number(match[1]) + 1;
      if (failPages.has(n))
        return route.fulfill({ status: 503, contentType: 'text/plain', body: 'synthetic failure' });
      if (holdPages.has(n)) {
        await delay(700);
        holdPages.delete(n);
      }
      return route.fulfill({ contentType: 'image/png', body: images.get(n) });
    }
    if (p === '/api/preferences/values/comicPdf') return route.fulfill({ json: { values, conflicts: [] } });
    if (p === '/api/preferences/comicPdf' && req.method() === 'PATCH') {
      Object.assign(values, req.postDataJSON());
      return route.fulfill({ json: { values, conflicts: [] } });
    }
    if (p.endsWith('/progress')) return route.fulfill({ json: { ...book, ...req.postDataJSON() } });
    if (p.endsWith('/opened')) return route.fulfill({ json: { lastReadAtIso: new Date().toISOString() } });
    return route.fulfill({ json: { items: [], books: [], notes: [], values: {}, conflicts: [], payload: {} } });
  };
  await page.route('**/*', routeRequest);
  const snap = async (name) => {
    if (out) await page.screenshot({ path: resolve(out, name + '.png') });
  };
  await page.goto(origin + '/read/comic-local');
  try {
    await page.waitForFunction(() => {
      const im = document.querySelector('[data-comic-page="1"] img');
      return im?.naturalWidth > 0;
    });
  } catch (error) {
    console.error(
      'BODY',
      await page.locator('body').innerText(),
      'ERRORS',
      JSON.stringify(failures),
      'REQUESTS',
      JSON.stringify(requests),
    );
    await page.screenshot({ path: resolve(out, 'failure.png') });
    throw error;
  }
  await snap('01-cover');
  // Hold both pages for the first spread to assert that the cover stays put while loading.
  holdPages = new Set([2, 3]);
  const cover = await page.locator('[data-comic-page="1"] img').elementHandle();
  await page.getByTitle('下一页', { exact: true }).click();
  await delay(120);
  assert.equal(
    await cover.evaluate(
      (node) =>
        node === document.querySelector('[data-comic-held] img') &&
        node.naturalWidth > 0 &&
        getComputedStyle(node).visibility === 'visible',
    ),
    true,
  );
  assert.equal(
    await page.locator('[data-comic-page="2"] img').evaluate((el) => getComputedStyle(el).visibility),
    'hidden',
  );
  assert(await page.locator('[aria-hidden] [alt="第 1 页"]').count());
  await snap('02-held-cover');
  await page.waitForFunction(
    () =>
      document.querySelector('[data-comic-page="2"] img')?.naturalWidth > 0 &&
      document.querySelector('[data-comic-page="3"] img')?.naturalWidth > 0,
  );
  await page.waitForFunction(
    () =>
      !document.querySelector('[data-comic-held]') &&
      getComputedStyle(document.querySelector('[data-comic-page="2"] img')).visibility === 'visible',
  );
  assert.match(await page.locator('footer').innerText(), /2–3 \/ 8/);
  await snap('03-pair-2-3');
  // Fast reverse turn before destination response: only the latest requested destination may settle.
  holdPages = new Set([4, 5]);
  await page.getByTitle('下一页', { exact: true }).click();
  await page.getByTitle('上一页', { exact: true }).click();
  await page.waitForFunction(
    () =>
      document.querySelector('[data-comic-page="2"] img')?.naturalWidth > 0 &&
      document.querySelector('[data-comic-page="3"] img')?.naturalWidth > 0,
  );
  await delay(850);
  assert.match(await page.locator('footer').innerText(), /2–3 \/ 8/);
  await snap('04-reversed-fast-turn');
  // The timer is opt-in. When enabled it waits for the selected screen before starting each interval.
  await page.getByTitle('漫画阅读设置', { exact: true }).click();
  const setting = page.getByLabel('漫画自动翻页间隔');
  assert.equal(await setting.inputValue(), '5');
  await page.getByTitle('关闭', { exact: true }).click();
  await page.getByTitle('开始自动翻页', { exact: true }).click();
  await delay(5200);
  await page.waitForFunction(
    () =>
      document.querySelector('[data-comic-page="4"] img')?.naturalWidth > 0 &&
      document.querySelector('[data-comic-page="5"] img')?.naturalWidth > 0,
  );
  assert.match(await page.locator('footer').innerText(), /4–5 \/ 8/);
  await snap('05-timed-pair-4-5');
  // Manual turn still works after stopping the timer.
  await page.getByTitle('停止自动翻页', { exact: true }).click();
  await page.getByTitle('下一页', { exact: true }).click();
  await page.waitForFunction(
    () =>
      document.querySelector('[data-comic-page="6"] img')?.naturalWidth > 0 &&
      document.querySelector('[data-comic-page="7"] img')?.naturalWidth > 0,
  );
  assert.match(await page.locator('footer').innerText(), /6–7 \/ 8/);
  await snap('06-manual-next-spread');
  await page.getByTitle('下一页', { exact: true }).click();
  try {
    await page.getByText('第 8 页加载失败', { exact: true }).waitFor();
  } catch (error) {
    console.error('FAILURE BODY', await page.locator('body').innerText());
    throw error;
  }
  assert(
    (await page.locator('[aria-hidden] [alt="第 6 页"]').count()) ||
      (await page.locator('[aria-hidden] [alt="第 7 页"]').count()),
  );
  const retry = page.getByText('重试', { exact: true });
  assert(
    await retry.evaluate((node) => {
      for (let el = node; el; el = el.parentElement) {
        const style = getComputedStyle(el);
        if (style.visibility !== 'visible' || style.opacity === '0' || style.display === 'none') return false;
      }
      const rect = node.getBoundingClientRect();
      return node.contains(document.elementFromPoint(rect.x + rect.width / 2, rect.y + rect.height / 2));
    }),
    'the actual retry button must be painted and accessible above the held image',
  );
  await snap('06b-retry-visible');
  failPages.clear();
  await page.getByText('重试', { exact: true }).click();
  await page.waitForFunction(() => document.querySelector('[data-comic-page="8"] img')?.naturalWidth > 0);
  await snap('07-retry-page-8');
  assert.deepEqual(failures, []);
  // Persist a five-second interval with RTL single-page mode for a fresh browser.
  await page.getByTitle('漫画阅读设置', { exact: true }).click();
  const waitPreference = () =>
    page.waitForResponse(
      (r) =>
        r.request().method() === 'PATCH' && new URL(r.url()).pathname === '/api/books/comic-local/preferences',
    );
  let patchPromise = waitPreference();
  await page.getByLabel('漫画自动翻页间隔').selectOption('10');
  await patchPromise;
  patchPromise = waitPreference();
  await page.getByLabel('漫画自动翻页间隔').selectOption('5');
  await patchPromise;
  patchPromise = waitPreference();
  await page.getByTestId('comic-mode-rtl').click();
  await patchPromise;
  patchPromise = waitPreference();
  await page.getByTestId('comic-mode-single').click();
  await patchPromise;
  await page.getByTitle('关闭', { exact: true }).click();
  await browser.close();

  // New browser process, same synthetic cloud preference store. It must restore 5 s and stay manual.
  browser = await browserType.launch({
    executablePath: process.env.CHROME,
    args: engine === 'webkit' ? [] : ['--disable-gpu', '--no-sandbox'],
  });
  page = await browser.newPage({ viewport: { width: 1280, height: 800 }, reducedMotion: 'reduce' });
  page.setDefaultTimeout(12000);
  page.on('pageerror', (e) => failures.push(e.stack || e.message));
  await page.addInitScript(() => {
    window.EventSource = class extends EventTarget {
      constructor() {
        super();
        setTimeout(() => this.dispatchEvent(new Event('ready')), 5);
      }
      close() {}
    };
  });
  await page.route('**/*', routeRequest);
  await page.goto(origin + '/read/comic-local');
  await page.waitForFunction(() => document.querySelector('[data-comic-page="1"] img')?.naturalWidth > 0);
  await page.getByTitle('漫画阅读设置', { exact: true }).click();
  assert.equal(await page.getByLabel('漫画自动翻页间隔').inputValue(), '5');
  assert.equal(await page.getByTestId('comic-mode-rtl').getAttribute('aria-pressed'), 'true');
  assert.equal(await page.getByTestId('comic-mode-single').getAttribute('aria-pressed'), 'true');
  await page.getByTitle('关闭', { exact: true }).click();
  await delay(5500);
  assert.equal(
    await page.locator('[aria-label="漫画页码进度条"]').inputValue(),
    '1',
    'fresh browser must not auto-start',
  );
  // Manually start, then simulate the browser's real visibility event. A hidden interval must not catch up.
  await page.getByTitle('开始自动翻页', { exact: true }).click();
  await delay(2200);
  await page.evaluate(() => {
    Object.defineProperty(document, 'visibilityState', { configurable: true, get: () => 'hidden' });
    document.dispatchEvent(new Event('visibilitychange'));
  });
  await delay(5500);
  assert.equal(
    await page.locator('[aria-label="漫画页码进度条"]').inputValue(),
    '1',
    'hidden time must not trigger a page turn',
  );
  await page.evaluate(() => {
    Object.defineProperty(document, 'visibilityState', { configurable: true, get: () => 'visible' });
    document.dispatchEvent(new Event('visibilitychange'));
  });
  await page.waitForFunction(
    () => document.querySelector('[data-comic-page="2"] img')?.naturalWidth > 0,
    undefined,
    { timeout: 7500 },
  );
  assert.equal(await page.locator('[aria-label="漫画页码进度条"]').inputValue(), '2');
  await snap('08-fresh-rtl-single-timed');
  // Change the same cloud preference to RTL pair while auto is active. The drawer pauses the timer.
  await page.getByTitle('漫画阅读设置', { exact: true }).click();
  patchPromise = waitPreference();
  await page.getByTestId('comic-mode-double').click();
  await patchPromise;
  await page.getByTitle('关闭', { exact: true }).click();
  await page.waitForFunction(
    () =>
      document.querySelector('[data-comic-page="4"] img')?.naturalWidth > 0 &&
      document.querySelector('[data-comic-page="5"] img')?.naturalWidth > 0,
    undefined,
    { timeout: 9000 },
  );
  assert.match(await page.locator('footer').innerText(), /4–5 \/ 8/);
  await snap('09-rtl-pair-timed');
  await browser.close();

  // A second new browser process reads the same persisted interval but never starts by itself.
  browser = await browserType.launch({
    executablePath: process.env.CHROME,
    args: engine === 'webkit' ? [] : ['--disable-gpu', '--no-sandbox'],
  });
  page = await browser.newPage({ viewport: { width: 1280, height: 800 }, reducedMotion: 'reduce' });
  page.setDefaultTimeout(12000);
  page.on('pageerror', (e) => failures.push(e.stack || e.message));
  await page.addInitScript(() => {
    window.EventSource = class extends EventTarget {
      constructor() {
        super();
        setTimeout(() => this.dispatchEvent(new Event('ready')), 5);
      }
      close() {}
    };
  });
  await page.route('**/*', routeRequest);
  await page.goto(origin + '/read/comic-local');
  await page.waitForFunction(() => document.querySelector('[data-comic-page="1"] img')?.naturalWidth > 0);
  await page.getByTitle('漫画阅读设置', { exact: true }).click();
  assert.equal(await page.getByLabel('漫画自动翻页间隔').inputValue(), '5');
  assert.equal(await page.getByTestId('comic-mode-rtl').getAttribute('aria-pressed'), 'true');
  assert.equal(await page.getByTestId('comic-mode-double').getAttribute('aria-pressed'), 'true');
  await page.getByTitle('关闭', { exact: true }).click();
  await delay(5500);
  assert.equal(
    await page.locator('[aria-label="漫画页码进度条"]').inputValue(),
    '1',
    'second fresh browser must not auto-start',
  );
  assert.deepEqual(failures, []);
  console.log(
    'PASS synthetic ' +
      engine +
      ' comic: screen retention, paired readiness, reversal, failure retry, saved timer interval, manual-only start in two fresh browsers, LTR/RTL timed page turns, hidden-time pause',
  );
} finally {
  if (browser) await browser.close();
  await dev.close();
}

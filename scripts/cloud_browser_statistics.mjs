// Launched by test/service/cloud_statistics_test.dart with its disposable hub.
import assert from 'node:assert/strict';
import { resolve } from 'node:path';
import { setTimeout as delay } from 'node:timers/promises';
import { createServer } from '../web_client/node_modules/vite/dist/node/index.js';

const { chromium } = await import(process.env.PLAYWRIGHT || 'playwright-core');
const target = process.env.ANX_TEMP_HUB;
assert.match(target, /^http:\/\/127\.0\.0\.1:\d+$/);
const dev = await createServer({
  root: resolve('web_client'),
  cacheDir: resolve(process.env.ANX_TEMP_DIR, 'vite'),
  server: { host: '127.0.0.1', port: 0, hmr: false, watch: null, proxy: { '/api': { target } } },
  logLevel: 'error',
});
const first = '2026-12-31',
  second = '2027-01-01';
let browser, page;
try {
  await dev.listen();
  const url = dev.resolvedUrls.local[0];
  browser = await chromium.launch({
    executablePath: process.env.CHROME,
    args: ['--disable-gpu', '--no-sandbox', '--host-resolver-rules=MAP * ~NOTFOUND, EXCLUDE 127.0.0.1'],
  });
  console.log('Chromium', browser.version());
  page = await browser.newPage({
    viewport: { width: 390, height: 844 },
    timezoneId: 'Asia/Shanghai',
    reducedMotion: 'reduce',
  });
  page.setDefaultTimeout(18000);
  const errors = [];
  page.on('pageerror', (e) => errors.push(String(e)));
  const button = (name) => page.getByRole('button', { name, exact: true });
  await page.goto(url);
  const input = page.locator('input[type=password]');
  await input.fill(process.env.ANX_TEMP_PASSWORD);
  await input.press('Enter');
  await page.getByText('shared', { exact: true }).first().waitFor();
  const book = await page.evaluate(
    async () => (await (await import('/src/api/client.ts')).api.listBooks()).books[0],
  );
  assert.equal(book.conflictNoteCount, 1);
  assert.equal(book.noteCount, 4);
  const stats = () =>
    page.evaluate(async (d) => (await import('/src/api/client.ts')).api.getStatistics(d), second);
  await page.clock.setFixedTime(new Date('2027-01-01T00:01:00+08:00'));
  await page.goto(url + 'statistics');
  await button('调整看板').click();
  for (const name of ['书库概览', '笔记总数']) await page.getByLabel(name, { exact: true }).check();
  await button('保存看板').click();
  const library = page.getByTestId('stats-tile-libraryTotals');
  await library.getByText('1 本 · 2 天 · 4 条笔记').waitFor();
  await page.getByTestId('stats-tile-notesTotal').getByText('2 条想法 · 2 条批注').waitFor();
  await page
    .getByTestId('rt-row-' + second)
    .getByText('00:00:15')
    .waitFor();
  await page
    .getByTestId('rt-row-' + first)
    .getByText('00:05:00')
    .waitFor();
  await page.getByTestId('stats-period-year').click();
  assert.equal(await page.getByTestId('rt-row-' + first).count(), 0);
  await page.getByTestId('stats-period-all').click();
  await page.getByTestId('rt-row-' + first).waitFor();
  await page.getByTestId('rt-edit-' + first).click();
  const dialog = page.getByRole('dialog');
  await dialog.getByLabel('分钟').fill('4');
  await page.evaluate(
    async ({ bookKey, date }) => {
      const { api } = await import('/src/api/client.ts');
      for (const seconds of [0, 300]) await api.setReadingTime({ bookKey, date, seconds });
    },
    { bookKey: book.bookKey, date: first },
  );
  page.once('dialog', (d) => d.accept());
  await page.getByTestId('stats-save-time-btn').click();
  await dialog.getByText(/时长已更新/).waitFor();
  await dialog.getByText('取消').click();
  assert.equal((await stats()).totalSeconds, 315);
  console.log(
    'PASS cross-year week vs year, book/day/annotation counters and stale same-total edit rejection',
  );
  await page.evaluate(
    async (b) => (await import('/src/api/client.ts')).api.deleteBook(b.bookKey, b.deleteHlc),
    book,
  );
  await page.reload();
  await library.getByText('1 本 · 2 天 · 4 条笔记').waitFor();
  await page.getByText(/累计数据保留/).waitFor();
  assert.equal(await page.getByTestId('rt-row-' + first).count(), 0);
  assert.equal(await page.getByTitle('查看与编辑本书每日时长').count(), 0);
  await page.evaluate(async (key) => (await import('/src/api/client.ts')).api.restoreBook(key), book.bookKey);
  await page.reload();
  await page.getByTestId('rt-row-' + first).waitFor();
  console.log('PASS trash keeps totals, hides unavailable book actions, restore recovers day detail');
  const writes = [], visits = [];
  page.on('request', (req) => {
    if (req.url().endsWith('/reading-time') && req.method() === 'POST') writes.push(req.postDataJSON());
    if (req.url().endsWith('/opened') && req.method() === 'POST') visits.push(req.postDataJSON());
  });
  const reader = url + 'read/' + encodeURIComponent(book.bookKey);
  const ready = async () => {
    await page.goto(reader);
    await page.waitForFunction(
      () => document.querySelector('iframe')?.contentWindow.reader?.view?.lastLocation?.cfi,
    );
  };
  await page.clock.setFixedTime(new Date('2026-12-31T23:59:57.500+08:00'));
  await ready();
  await page.waitForTimeout(6300);
  await page.evaluate(() => {
    for (let i = 0; i < 2; i++) window.dispatchEvent(new Event('pagehide'));
  });
  await page.waitForTimeout(5500);
  assert.equal(writes.length, 2);
  assert.equal(writes[0].date, first);
  assert.equal(writes[0].deltaSeconds, 2);
  assert.equal(writes[1].date, second);
  assert(writes[1].deltaSeconds >= 4 && writes[1].deltaSeconds <= 7);
  await page.clock.setFixedTime(new Date('2027-01-01T00:00:33+08:00'));
  await page.evaluate(() => window.dispatchEvent(new Event('pageshow')));
  await delay(2550);
  await page.evaluate(() => window.dispatchEvent(new Event('focus')));
  await delay(3050);
  await page.context().setOffline(true);
  await page.evaluate(() => window.dispatchEvent(new Event('pagehide')));
  const pending = () =>
    page.evaluate(async () =>
      (await import('/src/api/client.ts')).outbox.pending().filter((w) => w.kind === 'reading-time'),
    );
  assert.deepEqual(await pending(), []);
  await page.context().setOffline(false);
  await page.reload();
  await page.waitForFunction(
    () => document.querySelector('iframe')?.contentWindow.reader?.view?.lastLocation?.cfi,
  );
  assert.deepEqual(await pending(), []);
  const unique = new Map(writes.map((item) => [item.idempotencyKey, item]));
  assert.equal(unique.size, 2);
  assert.equal(writes.length, 2, 'disconnect discards unconfirmed seconds, without automatic replay');
  const expected = 15 + writes[1].deltaSeconds;
  assert.deepEqual((await stats()).byDate, { [first]: 302, [second]: expected });
  await ready();
  await page.getByLabel('返回书架').click();
  await page.getByText('shared', { exact: true }).first().waitFor();
  assert.deepEqual((await stats()).byDate, { [first]: 302, [second]: expected });
  assert.deepEqual(errors, []);
  console.log(
    'PASS local midnight, paused 5.5s, repeated focus, disconnect without replay, reconnect and short reopen',
    JSON.stringify((await stats()).byDate),
  );

  // Exercise an unavailable first image with a successful hidden preload.
  // Only the book representation and the two comic images are simulated.
  const key = encodeURIComponent(book.bookKey);
  await page.route(
    (u) => u.pathname === '/api/books/' + key,
    (r) =>
      r.fulfill({
        json: { ...book, format: 'cbz', lastReadPosition: '', readingPercentage: 0 },
      }),
  );
  await page.route('**/api/comics/*/manifest*', (r) => r.fulfill({ json: { pageCount: 2 } }));
  let preloaded = false;
  await page.route('**/api/comics/*/page/*', (r) => {
    if (new URL(r.request().url()).pathname.endsWith('/0')) return r.abort();
    preloaded = true;
    return r.fulfill({
      contentType: 'image/svg+xml',
      body: '<svg xmlns="http://www.w3.org/2000/svg" width="100" height="200"/>',
    });
  });
  const sent = writes.length;
  assert.equal(visits.length, 2, 'one visit per successful primary reader');
  const opened = visits.length;
  await page.goto(reader);
  await button('重试').waitFor();
  await delay(5500);
  assert(preloaded);
  await page.getByTitle('返回书架').click();
  await page.getByText('shared', { exact: true }).first().waitFor();
  assert.equal(writes.length, sent);
  assert.equal(visits.length, opened, 'a successful hidden preload is not a visit');
  assert.deepEqual(errors, []);
  console.log('PASS comic failed first page and successful preload for 5.5s, zero additional writes');
} catch (e) {
  console.error((await page?.locator('body').innerText())?.slice(0, 1600));
  throw e;
} finally {
  await browser?.close();
  await dev.close();
}

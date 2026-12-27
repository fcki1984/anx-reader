// Disposable browser profiles + intercepted API. No library, account or model required.
import assert from 'node:assert/strict';
import { epub } from './cloud_browser_epub_fixture.mjs';
import { resolve } from 'node:path';
import { setTimeout as delay } from 'node:timers/promises';
import { createServer } from '../web_client/node_modules/vite/dist/node/index.js';

const playwright = await import(process.env.PLAYWRIGHT || 'playwright-core');
const { chromium } = playwright.default ?? playwright;
const book = {
  title: 'Progress',
  bookKey: 'test',
  format: 'epub',
  fileSha256: 'edition',
  filePath: 'test.epub',
  progressHlc: 'test-hlc',
  hasFile: true,
  lastReadPosition: '',
  readingPercentage: 0,
  progressUpdateTimeIso: new Date(0).toISOString(),
};
const writes = [],
  errors = [];
const dev = await createServer({
  root: resolve('web_client'),
  server: { host: '127.0.0.1', port: 0, hmr: false },
  logLevel: 'error',
});
let browser;
try {
  await dev.listen();
  const url = 'http://127.0.0.1:' + dev.httpServer.address().port + '/read/test';
  browser = await chromium.launch({
    executablePath: process.env.CHROME,
    args: ['--disable-gpu', '--no-sandbox'],
  });
  console.log('Chromium', browser.version());
  async function open(id, width, height) {
    const page = await browser.newPage({ viewport: { width, height }, reducedMotion: 'reduce' });
    page.setDefaultTimeout(10000);
    page.on('pageerror', (e) => {
      errors.push(e.message);
      console.error(e.message);
    });
    await page.addInitScript(() => {
      window.EventSource = class extends EventTarget {
        constructor() {
          super();
          window.source = this;
        }
        close() {}
      };
    });
    await page.route('**/*', (route) => {
      const req = route.request(),
        { origin, pathname } = new URL(req.url());
      if (origin !== new URL(url).origin) return route.abort();
      if (!pathname.startsWith('/api/')) return route.continue();
      if (pathname.endsWith('/test.epub'))
        return route.fulfill({ contentType: 'application/epub+zip', body: epub });
      if (pathname === '/api/auth/me')
        return route.fulfill({ json: { deviceId: id, libraryId: 'demo', generation: '1' } });
      if (pathname === '/api/books/test') return route.fulfill({ json: book });
      if (pathname.endsWith('/progress') || pathname.endsWith('/reading-time')) {
        const data = req.postDataJSON();
        writes.push({ id, ...data });
        console.log(id, data);
        if (data.lastReadPosition) {
          Object.assign(book, data, { progressUpdateTimeIso: data.readAt });
          return route.fulfill({ json: book });
        }
      }
      return route.fulfill({
        json: {
          payload: {},
          values: {},
          conflicts: [],
          items: [],
          notes: [],
          themes: [],
          groups: [],
          tags: [],
          books: [],
        },
      });
    });
    await page.goto(url);
    await ready(page);
    return page;
  }
  async function ready(page) {
    await page.waitForFunction(
      () => document.querySelector('iframe')?.contentWindow.reader?.view?.lastLocation?.cfi,
    );
    await delay(400);
  }
  const position = (page) =>
    page.evaluate(() => {
      const { cfi, fraction } = document.querySelector('iframe').contentWindow.reader.view.lastLocation;
      return { lastReadPosition: cfi, readingPercentage: fraction };
    });
  const visible = (page, loc) =>
    page.evaluate(async (cfi) => {
      const w = document.querySelector('iframe').contentWindow;
      return (await w.__anxBookmark([cfi])) === cfi;
    }, loc.lastReadPosition);
  const pending = (page) => page.evaluate(async () => (await import('/src/api/client.ts')).outbox.pending());
  const next = async (page) => {
    const before = await position(page);
    await page.getByTitle('下一页 (→)').click();
    await page.waitForFunction(
      (cfi) => document.querySelector('iframe').contentWindow.reader.view.lastLocation.cfi !== cfi,
      before.lastReadPosition,
    );
    return position(page);
  };
  const progress = () => writes.filter((row) => row.lastReadPosition);
  const a = await open('A', 1080, 758);
  await next(a);
  const original = await next(a);
  await delay(1800);
  assert.equal(book.lastReadPosition, original.lastReadPosition);
  assert.equal(book.readingPercentage, original.readingPercentage);
  await a.close();

  // Go offline before a passive restore could reach the debounce timer.
  const offline = await open('offline', 395, 720);
  await offline.context().setOffline(true);
  await delay(1800);
  assert(await visible(offline, original));
  await offline.getByLabel('返回书架').click();
  assert.equal((await pending(offline)).filter((row) => row.kind === 'progress').length, 0);
  await offline.close();
  assert.equal(progress().length, 1);
  console.log('PASS offline passive restore and return do not enqueue progress');

  const b = await open('B', 395, 720);
  const view = await position(b);
  console.log('B viewport', view);
  assert.notEqual(view.lastReadPosition, original.lastReadPosition);
  assert(await visible(b, original));
  await delay(1800);
  assert.equal(progress().length, 1, 'opening on another screen must not send a new position');
  await b.setViewportSize({ width: 845, height: 662 });
  await b.getByTitle('排版与主题').click();
  await b.getByLabel('字号', { exact: true }).press('ArrowRight');
  await delay(1800);
  assert(await visible(b, original));
  await b.getByText('文字、边距与分栏').click();
  await b.getByLabel('简繁转换').selectOption('s2t');
  await b.getByLabel('关闭排版').click();
  await delay(1800);
  assert(await visible(b, original));
  await b.evaluate(() => window.dispatchEvent(new Event('pagehide')));
  await delay(300);
  assert(
    writes.some((row) => row.id === 'B' && row.deltaSeconds >= 5),
    'read time still recorded',
  );
  await b.reload();
  await ready(b);
  assert(await visible(b, original));
  assert.equal(progress().length, 1);
  console.log('PASS open, resize, font size, conversion, pagehide, time and reload');

  const remote = async (seq, loc) => {
    Object.assign(book, loc);
    await b.evaluate(
      ({ seq, loc }) => {
        const changes = [{ type: 'book.progress', bookKey: 'test', ...loc }];
        window.source.dispatchEvent(
          new MessageEvent('sync', {
            data: JSON.stringify({ seq, sourceDevice: 'A', changes }),
          }),
        );
      },
      { seq, loc },
    );
    await b.getByRole('button', { name: '跳转', exact: true }).waitFor();
  };
  const far = {
    lastReadPosition: original.lastReadPosition.replace('/6/2!', '/6/4!'),
    readingPercentage: 0.62,
  };
  await remote(1, far);
  await b.evaluate(() => window.dispatchEvent(new Event('pagehide')));
  assert.equal(progress().length, 1);
  await b.getByRole('button', { name: '跳转', exact: true }).click();
  await delay(1800);
  assert(await visible(b, far));
  assert.equal(progress().length, 1, 'accept remote update without echoing new page start');
  const samePosition = (row, loc) => {
    assert.equal(row.lastReadPosition, loc.lastReadPosition);
    assert.equal(row.readingPercentage, loc.readingPercentage);
  };
  await b.getByText('回到原位置').click();
  await delay(500);
  samePosition(progress()[1], original);
  assert(await visible(b, original));
  await remote(2, far);
  await b.getByLabel('保留当前位置').click();
  await delay(300);
  samePosition(progress()[2], original);
  console.log('PASS SSE jump, undo, keep local original CFI and percentage');

  await b.context().setOffline(true);
  await b.setViewportSize({ width: 693, height: 807 });
  await delay(1800);
  assert(await visible(b, original));
  assert.equal((await pending(b)).filter((row) => row.kind === 'progress').length, 0);
  const turned = await next(b);
  await b.setViewportSize({ width: 489, height: 689 });
  await delay(300);
  assert(await visible(b, turned));
  await b.getByLabel('返回书架').click();
  const local = (await pending(b)).filter((row) => row.kind === 'progress');
  assert.equal(local.length, 1);
  samePosition(local[0].body, turned);
  await b.context().setOffline(false);
  await delay(500);
  samePosition(progress()[3], turned);
  assert.equal((await pending(b)).filter((row) => row.kind === 'progress').length, 0);
  console.log('PASS offline open, page turn, reflow before debounce, return and reconnect');

  // A newer position arrives on the server while the detail query is
  // still cached and the reader is unmounted. No simulated SSE this time.
  Object.assign(book, original);
  await b.goBack();
  await ready(b);
  assert(await visible(b, original), 'reopen must fetch current progress before mounting');
  console.log('PASS reopen from shelf without SSE');
  await b.getByTitle('目录与书签').click();
  await b.locator('aside').getByText('Second', { exact: true }).click();
  await delay(1800);
  assert(progress()[4].lastReadPosition.includes('/6/4!'));
  await b.locator('aside').waitFor({ state: 'hidden' });
  await b.locator('footer input').press('Home');
  await delay(1800);
  samePosition(progress()[5], await position(b));
  assert(progress()[5].readingPercentage < 0.01);
  await b.goto(url + '?sha=edition&cfi=' + encodeURIComponent(original.lastReadPosition));
  await ready(b);
  await delay(1800);
  assert.equal(progress()[6].lastReadPosition, original.lastReadPosition);
  console.log('PASS table of contents, progress slider, explicit CFI link');
  await b.getByTitle('排版与主题').click();
  await b.getByRole('button', { name: '滚动', exact: true }).click();
  await b.getByLabel('关闭排版').click();
  await delay(1800);
  assert.equal(progress().length, 7, 'switching to scroll mode is not reading progress');
  const beforeScroll = await position(b);
  await b.mouse.move(260, 340);
  await b.mouse.wheel(0, 370);
  await delay(300);
  await b.mouse.wheel(0, 270);
  await delay(2100);
  const scrolled = await position(b);
  assert.notEqual(beforeScroll.lastReadPosition, scrolled.lastReadPosition);
  samePosition(progress()[7], scrolled);
  console.log('PASS scroll mode reflow, wheel');
  await b.getByTitle('阅读聚焦模式').click();
  const focus = b.frameLocator('iframe').first().locator('#anx-reading-focus');
  await focus.locator('[data-action=sentence]').click();
  await focus.locator('[data-action=next]').click();
  await delay(1800);
  samePosition(progress()[8], await position(b));
  console.log('PASS focus next sentence');
  await b.close();

  // The sync panel can resolve a conflict while the chapter is still loading.
  // Pause only the synthetic file, then issue the real outbox event.
  Object.assign(book, original);
  const c = await open('C', 577, 721);
  let deliver;
  const paused = new Promise((resolve) => {
    deliver = resolve;
  });
  await c.route('**/file/test.epub*', async (route) => {
    await paused;
    await route.fulfill({ contentType: 'application/epub+zip', body: epub });
  });
  const requested = c.waitForRequest('**/file/test.epub*');
  await c.reload({ waitUntil: 'domcontentloaded' });
  await requested;
  try {
    await c.evaluate(async (loc) => {
      const { resolvedProgressEvent } = await import('/src/api/readingOutbox.ts');
      window.dispatchEvent(new CustomEvent(resolvedProgressEvent, { detail: { bookKey: 'test', ...loc } }));
    }, far);
  } finally {
    deliver();
  }
  await ready(c);
  await delay(1800);
  assert(await visible(c, far));
  await c.getByLabel('返回书架').click();
  await delay(300);
  assert.equal(progress().length, 9);
  console.log('PASS conflict selection during frame load without echo');
  assert.deepEqual(errors, []);
} finally {
  await browser?.close();
  await dev.close();
}

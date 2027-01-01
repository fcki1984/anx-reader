// Disposable browser profiles + intercepted API. No library, account or model required.
import assert from 'node:assert/strict';
import { epub, makeEpub } from './cloud_browser_epub_fixture.mjs';
import { createMockState } from './cloud_browser_mock_state.mjs';
import { mkdtemp, rm } from 'node:fs/promises';
import { tmpdir } from 'node:os';
import { resolve } from 'node:path';
import { setTimeout as delay } from 'node:timers/promises';
import { createServer } from '../web_client/node_modules/vite/dist/node/index.js';

const playwright = await import(process.env.PLAYWRIGHT || 'playwright-core');
const { chromium } = playwright.default ?? playwright;
const mockState = createMockState();
const book = {
  title: 'Progress',
  author: 'Reader',
  groupKey: 'group:root',
  tagKeys: [],
  totalReadingSeconds: 0,
  isDeleted: false,
  createTimeIso: '2025-01-02T00:00:00Z',
  bookKey: 'test',
  format: 'epub',
  fileSha256: 'edition',
  filePath: 'test.epub',
  progressHlc: '000000000000000-0000-',
  serverSeq: 0,
  hasFile: true,
  lastReadPosition: '',
  readingPercentage: 0,
  progressUpdateTimeIso: new Date(0).toISOString(),
};
function commit({ lastReadPosition, readingPercentage, readAt }, device = 'A') {
  const now = Date.now();
  const seq = book.serverSeq + 1;
  const progressHlc = String(now).padStart(15, '0') + '-' + seq.toString(16).padStart(4, '0') + '-' + device;
  Object.assign(book, {
    lastReadPosition,
    readingPercentage,
    progressHlc,
    serverSeq: seq,
    progressUpdateTimeIso: readAt || new Date(now).toISOString(),
  });
  return { seq, progressHlc, lastReadPosition, readingPercentage };
}
const visits = [], reads = [];
let releaseVisit,
  releaseTurn,
  shelfRequests = 0;
const holdTurn = new Promise((resolve) => {
  releaseTurn = resolve;
});
const holdVisit = new Promise((resolve) => {
  releaseVisit = resolve;
});
const writes = [],
  errors = [];
const cacheDir = await mkdtemp(resolve(tmpdir(), 'anx-epub-progress-'));
const dev = await createServer({
  root: resolve('web_client'),
  // Keep late keepalive requests out of the developer's API proxy.
  cacheDir,
  server: { host: '127.0.0.1', port: 0, hmr: false, proxy: { '/api': { bypass: () => false } } },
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
  async function open(id, width, height, { file = epub, pageTurnStyle } = {}) {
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
          queueMicrotask(() => this.dispatchEvent(new Event('ready')));
        }
        close() {}
      };
    });
    await page.route('**/*', (route) => {
      const req = route.request(),
        { origin, pathname } = new URL(req.url());
      if (origin !== new URL(url).origin) return route.abort();
      if (!pathname.startsWith('/api/')) return route.continue();
      if (pathname === '/api/web/state') return mockState(route);
      if (pageTurnStyle && pathname === '/api/preferences/values/reading')
        return route.fulfill({ json: { values: { pageTurnStyle }, conflicts: [] } });
      if (pathname.endsWith('/test.epub'))
        return route.fulfill({ contentType: 'application/epub+zip', body: file });
      if (pathname === '/api/auth/me')
        return route.fulfill({ json: { deviceId: id, libraryId: 'demo', generation: '1' } });
      if (id === 'recent' && pathname === '/api/books') {
        shelfRequests++;
        const previous = {
          ...book,
          bookKey: 'previous',
          title: 'Previous',
          readingPercentage: 0.4,
          lastReadAtIso: '2025-01-03T00:00:00Z',
        };
        return route.fulfill({ json: { latestSeq: book.serverSeq, books: [previous, book] } });
      }
      if (pathname === '/api/books/test') {
        reads.push({ id, version: book.progressHlc, writes: writes.length });
        return route.fulfill({ json: book });
      }
      if (pathname === '/api/books/test/opened') {
        const payload = req.postDataJSON();
        assert.equal(payload.fileSha256, 'edition');
        assert.equal(payload.lastReadPosition, undefined);
        assert(payload.readAt.endsWith('Z'));
        visits.push({ id, ...payload });
        if (id === 'recent')
          return holdVisit.then(() => route.fulfill({ json: { lastReadAtIso: payload.readAt } }));
        book.lastReadAtIso = payload.readAt;
        return route.fulfill({ json: { lastReadAtIso: payload.readAt } });
      }
      if (pathname.endsWith('/progress') || pathname.endsWith('/reading-time')) {
        const data = req.postDataJSON();
        if (id === 'recent' && data.lastReadPosition)
          return holdTurn.then(() =>
            route.fulfill({
              json: {
                ...book,
                ...data,
                serverSeq: 1,
                progressHlc: 'moved',
                progressUpdateTimeIso: data.readAt,
                lastReadAtIso: data.readAt,
              },
            }),
          );
        writes.push({ id, ...data });
        console.log(id, data);
        if (data.lastReadPosition) {
          const expected = data.resolveProgressHlc ?? data.baseProgressHlc;
          if (expected === undefined || expected === book.progressHlc) commit(data, id);
          return route.fulfill({ json: book });
        }
        return route.fulfill({ json: { ok: true, seq: book.serverSeq + 1, totalReadingSeconds: data.deltaSeconds } });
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
    if (id === 'recent') {
      await page.goto(new URL(url).origin);
      await page.locator('[data-recent-book]').first().locator('strong').filter({ hasText: 'Previous' }).waitFor();
      await page.getByLabel('打开Progress', { exact: true }).click();
    } else await page.goto(url);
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
  book.readingPercentage = 0.001; // Already started, with an earlier timestamp than Previous.
  const recent = await open('recent', 1080, 758);
  const oldVersion = book.progressHlc;
  await recent.getByLabel('返回书架').click();
  await recent.locator('[data-recent-book]').first().locator('strong').filter({ hasText: 'Previous' }).waitFor();
  assert.deepEqual(await pending(recent), []);
  assert.equal(progress().length, 0);
  assert.equal(book.progressHlc, oldVersion);
  releaseVisit();
  await recent.locator('[data-recent-book]').first().locator('strong').filter({ hasText: 'Progress' }).waitFor();
  assert.equal(await recent.locator('[data-book]').first().getAttribute('data-book'), 'test');
  assert.deepEqual(await pending(recent), []);
  assert.equal(shelfRequests, 1, 'opening and closing does not refetch the whole bookshelf');
  assert.equal(visits.filter((v) => v.id === 'recent').length, 1);
  console.log(
    'PASS warm shelf and resume card update only after the visit receipt, no extra list or position write',
  );
  await recent.getByRole('button', { name: '立即续读《Progress》' }).click();
  await ready(recent);
  const warmTurn = await next(recent);
  const pct = Math.round(warmTurn.readingPercentage * 100) + '%';
  await recent.getByLabel('返回书架').click();
  const heading = recent.locator('[data-recent-book]').first().locator('strong').filter({ hasText: 'Progress' });
  await heading.waitFor();
  assert.deepEqual(await pending(recent), []);
  assert.equal(await heading.locator('..').getByText('已读 ' + pct, { exact: false }).count(), 0);
  releaseTurn();
  await heading
    .locator('..')
    .getByText('已读 ' + pct, { exact: false })
    .waitFor();
  await recent.locator('[data-book="test"]').getByText(pct, { exact: false }).waitFor();
  assert.deepEqual(await pending(recent), []);
  assert.equal(shelfRequests, 1, 'a page turn receipt does not refetch the whole bookshelf');
  assert.equal(visits.filter((v) => v.id === 'recent').length, 2);
  await recent.close();
  book.readingPercentage = 0;
  console.log(
    'PASS exact location and percentage only after the delayed receipt, one list total',
  );

  const a = await open('A', 1080, 758);
  await next(a);
  const original = await next(a);
  await delay(1800);
  assert.equal(visits.filter((v) => v.id === 'A').length, 1, 'one visit across repeated turns');
  assert.equal(book.lastReadPosition, original.lastReadPosition);
  assert.equal(book.readingPercentage, original.readingPercentage);
  await a.close();

  // Go offline before a passive restore could reach the debounce timer.
  const offline = await open('offline', 395, 720);
  await offline.context().setOffline(true);
  await offline.locator('iframe').waitFor({ state: 'detached' });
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
  assert.equal(
    visits.filter((v) => v.id === 'B').length,
    1,
    'restoring and resizing does not repeat the visit',
  );
  await b.reload();
  await ready(b);
  assert(await visible(b, original));
  assert.equal(progress().length, 1);
  console.log('PASS open, resize, font size, conversion, pagehide, time and reload');

  const warning = (page) => page.locator('[data-reading-alert="warning"]');
  const remote = async (page, loc, loading = false) => {
    const here = loading ? null : await position(page);
    const { seq, ...receipt } = commit(loc);
    await page.evaluate(
      ({ seq, loc }) => {
        const changes = [{ type: 'book.progress', bookKey: 'test', ...loc }];
        window.source.dispatchEvent(
          new MessageEvent('sync', {
            data: JSON.stringify({ seq, sourceDevice: 'A', changes }),
          }),
        );
      },
      { seq, loc: receipt },
    );
    // The toolbar may have auto-hidden after the previous location change.
    await page.getByRole('button', { name: '显示阅读工具栏', exact: true }).focus();
    await warning(page).waitFor();
    const rows = (await pending(page)).filter((r) => r.kind === 'progress');
    assert.equal(rows.length, 1);
    assert.equal(rows[0].conflict.serverSeq, seq);
    assert.equal(rows[0].conflict.progressHlc, receipt.progressHlc);
    if (here) assert.deepEqual(await position(page), here, 'a remote position must wait for a choice');
    assert.equal(await page.getByText(/条待同步|立即跳转|保留当前位置|回到原位置|留在这里/).count(), 0);
    assert.equal(await page.getByRole('button', { name: '跳转', exact: true }).count(), 0);
    return receipt.progressHlc;
  };
  const choose = async (page, side) => {
    const detail = page.getByRole('dialog', { name: '同步详情' });
    await warning(page).click();
    await detail.getByRole('button', { name: side === 'cloud' ? /使用云端位置/ : /使用当前页面位置/ }).click();
    await detail.waitFor({ state: 'hidden' });
    await warning(page).waitFor({ state: 'hidden' });
    assert.equal((await pending(page)).filter((row) => row.kind === 'progress').length, 0);
  };
  const far = {
    lastReadPosition: original.lastReadPosition.replace('/6/2!', '/6/4!'),
    readingPercentage: 0.62,
  };
  assert.notEqual(far.lastReadPosition, original.lastReadPosition);
  await remote(b, far);
  await b.evaluate(() => window.dispatchEvent(new Event('pagehide')));
  assert.equal(progress().length, 1);
  // Return from the simulated pagehide before interacting again. A page
  // left in the back-forward cache cannot receive an active reading turn.
  await b.evaluate(() => window.dispatchEvent(new PageTransitionEvent('pageshow', { persisted: true })));
  await choose(b, 'cloud');
  await delay(1800);
  assert(await visible(b, far));
  assert.equal(progress().length, 1, 'accept remote update without echoing new page start');
  const samePosition = (row, loc) => {
    assert.equal(row.lastReadPosition, loc.lastReadPosition);
    assert.equal(row.readingPercentage, loc.readingPercentage);
  };
  await remote(b, original);
  await choose(b, 'cloud');
  await delay(1800);
  assert.equal(progress().length, 1, 'returning by cloud choice must not write progress either');
  assert(await visible(b, original));
  const competingVersion = await remote(b, far);
  await choose(b, 'local');
  await delay(300);
  assert.equal(progress().length, 2);
  assert.equal(progress().at(-1).resolveProgressHlc, competingVersion);
  samePosition(progress().at(-1), original);
  samePosition(book, original);
  console.log(
    'PASS SSE waits for choice, cloud and return do not echo, local keeps exact CFI and percentage',
  );

  const baseVersion = book.progressHlc;
  const turned = await next(b);
  await b.context().setOffline(true);
  await b.locator('iframe').waitFor({ state: 'detached' });
  await b.setViewportSize({ width: 489, height: 689 });
  await delay(1800);
  assert.deepEqual(await pending(b), []);
  assert.equal(progress().length, 2);
  assert.notEqual(book.lastReadPosition, turned.lastReadPosition);
  await b.getByText(/重连后将核对并补记/).waitFor();
  const priorReads = reads.length;
  await b.context().setOffline(false);
  await ready(b);
  assert(await visible(b, turned));
  assert.equal(progress().length, 3);
  const resumed = progress().at(-1);
  assert.equal(resumed.baseProgressHlc, baseVersion);
  assert(reads.slice(priorReads).some(r => r.id === 'B' && r.version === baseVersion &&
    r.writes <= writes.indexOf(resumed)), 'reconnect must fetch the current version before replay');
  samePosition(resumed, turned);
  samePosition(book, turned);
  assert.deepEqual(await pending(b), []);
  console.log('PASS reconnect checks the cloud version and restores the last turn exactly once before debounce');
  await next(b);
  await b.getByLabel('返回书架').click();
  await delay(400);
  assert.equal(progress().length, 4);

  // A newer position arrives on the server while the detail query is
  // still cached and the reader is unmounted. No simulated SSE this time.
  commit(original);
  await b.goBack();
  await ready(b);
  assert(await visible(b, original), 'reopen must fetch current progress before mounting');
  console.log('PASS reopen from shelf without SSE');
  await b.getByTitle('目录与书签').click();
  await b.locator('aside').getByText('Second', { exact: true }).click();
  await delay(1800);
  assert.equal(progress().length, 5);
  assert(progress().at(-1).lastReadPosition.includes('/6/4!'));
  await b.locator('aside').waitFor({ state: 'hidden' });
  await b.locator('footer input').press('Home');
  await delay(1800);
  assert.equal(progress().length, 6);
  samePosition(progress().at(-1), await position(b));
  assert(progress().at(-1).readingPercentage < 0.01);
  await b.goto(url + '?sha=edition&cfi=' + encodeURIComponent(original.lastReadPosition));
  await ready(b);
  await delay(1800);
  assert.equal(progress().length, 7);
  assert.equal(progress().at(-1).lastReadPosition, original.lastReadPosition);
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
  assert.equal(progress().length, 8);
  samePosition(progress().at(-1), scrolled);
  console.log('PASS scroll mode reflow, wheel');
  await b.getByRole('button', { name: '显示阅读工具栏', exact: true }).focus();
  await b.getByTitle('聚焦阅读').click();
  const focus = b.frameLocator('iframe').first().locator('#anx-reading-focus');
  await focus.locator('[data-action=sentence]').click();
  await focus.locator('[data-action=next]').click();
  await delay(1800);
  assert.equal(progress().length, 9);
  samePosition(progress().at(-1), await position(b));
  console.log('PASS focus next sentence');
  await b.close();

  // The sync panel can resolve a conflict while the chapter is still loading.
  // Hold the synthetic file until the real sync dialog resolves a cloud choice.
  commit(original);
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
    await remote(c, far, true);
    await choose(c, 'cloud');
    assert.equal(progress().length, 9);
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
  await c.close();

  // A non-linear appendix is addressable, but not part of the reading order.
  for (const [width, height, pageTurnStyle, lastLines] of [
    [1200, 820, 'noAnimation', 1], [360, 670, 'scroll', 137],
  ]) {
    commit({ lastReadPosition: '', readingPercentage: 0 });
    const file = makeEpub('End', '', 'Progress', { lastLines, appendix: true });
    const p = await open('end', width, height, { file, pageTurnStyle });
    const slider = p.locator('footer input');
    const saved = async (complete) => {
      await delay(1900);
      const here = await position(p);
      assert.equal(here.readingPercentage === 1, complete);
      assert.equal(book.readingPercentage === 1, complete);
      assert.equal(book.lastReadPosition, here.lastReadPosition);
      if (!await slider.count()) await p.getByRole('button', { name: '显示阅读工具栏', exact: true }).focus();
      assert.equal((await slider.getAttribute('aria-valuetext')) === '100%', complete);
    };
    await slider.press('End');
    await saved(true);
    assert.match(book.lastReadPosition, /\/6\/4!/);
    await p.getByTitle('上一页 (←)').click();
    await saved(false);
    await next(p);
    await saved(true);
    if (pageTurnStyle === 'scroll') {
      // The final pixel may not change either endpoint of the visible CFI.
      await p.mouse.move(width / 2, height / 2);
      await p.mouse.wheel(0, -1);
      await saved(false);
      await p.mouse.wheel(0, 1);
      await saved(true);
    }
    await p.reload();
    await ready(p);
    assert.equal((await position(p)).readingPercentage, 1);
    for (const complete of [true, false]) {
      if (!complete) {
        await slider.press('Home');
        await saved(false);
      }
      const prior = book.readingPercentage;
      await p.evaluate(() => document.querySelector('iframe').contentWindow.goToHref('c.xhtml'));
      await saved(complete);
      assert.match(book.lastReadPosition, /\/6\/6!/);
      assert.equal(book.readingPercentage, prior);
      await p.reload();
      await ready(p);
      assert.equal((await position(p)).readingPercentage, prior);
      assert.match((await position(p)).lastReadPosition, /\/6\/6!/);
    }
    await p.close();
    console.log('PASS exact final screen and non-linear appendix', width, pageTurnStyle);
  }
  assert.deepEqual(errors, []);
} finally {
  await browser?.close();
  await dev.close();
  await rm(cacheDir, { recursive: true, force: true });
}

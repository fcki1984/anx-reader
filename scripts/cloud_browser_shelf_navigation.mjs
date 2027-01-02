// Disposable browser, in-memory books and intercepted HTTP only.
import assert from 'node:assert/strict';
import { mkdtemp, rm } from 'node:fs/promises';
import { tmpdir } from 'node:os';
import { resolve } from 'node:path';
import { createServer } from '../web_client/node_modules/vite/dist/node/index.js';
import { createMockState } from './cloud_browser_mock_state.mjs';

const { chromium } = await import(process.env.PLAYWRIGHT || 'playwright-core');
const cacheDir = await mkdtemp(resolve(tmpdir(), 'anx-shelf-'));
const dev = await createServer({
  root: resolve('web_client'), cacheDir, logLevel: 'error',
  server: { host: '127.0.0.1', port: 0, hmr: false, proxy: { '/api': { bypass: () => false } } },
});
const book = (id, comic = false) => ({
  bookKey: (comic ? 'comic' : 'book') + id, title: (comic ? '漫游' : '云上来信') + id,
  author: '演示作者', format: comic ? 'cbz' : 'epub', rating: 0, fileSha256: 'demo', hasFile: true,
  filePath: id + (comic ? '.cbz' : '.epub'), groupKey: 'group:root', tagKeys: [], isDeleted: false,
  createTimeIso: '2025-01-02T00:00:00Z', lastReadAtIso: new Date(Date.UTC(2026, 8, 24 - id)).toISOString(),
  lastReadPosition: comic ? 'cbz:1:12:60:0' : 'epubcfi(/6/2)', readingPercentage: comic ? .2 : .01 * id,
  progressUpdateTimeIso: '2025-01-02T00:00:00Z', totalReadingSeconds: id * 60,
});
const books = Array.from({ length: 19 }, (_, i) => book(i + 1)).concat([book(1, true), book(2, true)]);
const checkBounds = async (page) => {
  const clipped = await page.evaluate(() => Array.from(document.querySelectorAll('nav.anx-rail, .anx-page-actions, body, .anx-shelf-header')).filter(
    el => el.scrollWidth > el.clientWidth + 1).map(el => el.className));
  assert.deepEqual(clipped, []);
};
let browser;
try {
  await dev.listen();
  const url = 'http://127.0.0.1:' + dev.httpServer.address().port;
  browser = await chromium.launch({ executablePath: process.env.CHROME, args: ['--disable-gpu', '--no-sandbox'] });
  const errors = [];
  const page = await browser.newPage({ viewport: { width: 1024, height: 768 }, reducedMotion: 'reduce' });
  page.setDefaultTimeout(12000);
  page.on('pageerror', e => { errors.push(e.message); console.error(e.message); });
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
  const state = createMockState();
  let snapshots = 0;
  await page.route('**/*', route => {
    const { pathname, origin } = new URL(route.request().url());
    if (origin !== url) return route.abort();
    if (!pathname.startsWith('/api/')) return route.continue();
    if (pathname === '/api/auth/me')
      return route.fulfill({ json: { deviceId: 'web', libraryId: 'demo', generation: '1' } });
    if (pathname === '/api/web/state') {
      if (route.request().method() === 'GET') snapshots++;
      return state(route);
    }
    if (pathname === '/api/books') return route.fulfill({ json: { books, latestSeq: 1 } });
    return route.fulfill({ json: { payload: {}, values: {}, conflicts: [], items: [], notes: [], themes: [],
      groups: [], tags: [], books: [], records: [], models: [], sessions: [], hits: [], turns: [] } });
  });
  const shot = async name => {
    if (process.env.SHELF_SHOTS) await page.screenshot({ path: resolve(process.env.SHELF_SHOTS, name + '.png') });
  };
  const nav = page.locator('nav.anx-rail');
  const search = page.locator('[data-testid=global-search-btn]');
  const cloud = page.locator('[data-reading-alert]');
  const first = page.locator('[data-recent-book=book1]');
  const button = name => page.getByRole('button', { name, exact: true });
  const visible = () => page.locator('[data-recent-book]').evaluateAll(nodes =>
    nodes.filter(el => {
      const box = el.getBoundingClientRect();
      return box.left >= 0 && box.right <= innerWidth;
    }).map(el => el.dataset.recentBook));
  await page.goto(url);
  for (const [width, n] of [[1024, 3], [820, 2], [414, 1], [320, 1]]) {
    await page.setViewportSize({ width, height: 770 });
    await first.waitFor();
    await page.waitForFunction(count =>
      document.querySelector('[data-recent-book]')?.parentElement?.children.length === count, n);
    assert.deepEqual(await visible(), Array.from({ length: n }, (_, i) => 'book' + (i + 1)));
    assert.equal(await search.count(), 1);
    assert.equal(await cloud.count(), 1);
    await checkBounds(page);
    await shot('shelf-' + width);
    const centers = async () => nav.locator('.anx-search, .anx-nav-item').evaluateAll(nodes =>
      nodes.map(n => Math.round(n.getBoundingClientRect().y)));
    const home = await centers();
    await search.click();
    await page.getByRole('dialog', { name: '全库搜索' }).waitFor();
    await page.keyboard.press('Escape');
    await page.getByRole('dialog', { name: '全库搜索' }).waitFor({ state: 'detached' });
    const left = (await first.boundingBox()).x;
    await button('向后浏览最近阅读').click();
    await page.waitForFunction(({ n, left }) => Math.abs(document.querySelector(
      '[data-recent-book=book' + (n + 1) + ']')?.getBoundingClientRect().left - left) < 1, { n, left });
    assert.equal((await visible())[0], 'book' + (n + 1));
    await button('漫画').click();
    await page.locator('[data-recent-book=comic1]').waitFor();
    assert.equal(await page.locator('[data-recent-book^=book]').count(), 0);
    await button('书籍').click();
    await first.waitFor();
    await nav.locator('a[href="/notes"]').click();
    await page.getByRole('heading', { name: '笔记中心' }).waitFor();
    await checkBounds(page);
    assert.equal(await nav.locator('.anx-nav-item').count(), 5);
    if (width > 600) {
      const center = async el => { const r = await el.boundingBox(); return r.x + r.width / 2; };
      assert(Math.abs(await center(nav) - await center(search)) < 1);
      assert((await cloud.boundingBox()).y < (await search.boundingBox()).y);
      assert((await search.boundingBox()).y < (await nav.locator('a[href="/"]').boundingBox()).y);
      assert.deepEqual(await centers(), home);
      assert.equal(await cloud.innerText(), '已连接');
    } else {
      assert.equal(await nav.locator('button.anx-search, [data-reading-alert]').count(), 0);
      assert((await search.boundingBox()).y < 50);
      assert((await cloud.boundingBox()).x > (await search.boundingBox()).x);
    }
    await shot('notes-' + width);
    await search.click();
    await page.getByRole('dialog', { name: '全库搜索' }).waitFor();
    await page.keyboard.press('Escape');
    await cloud.click();
    await page.getByRole('dialog', { name: '同步详情' }).waitFor();
    await page.keyboard.press('Escape');
    await nav.locator('a[href="/"]').click();
    await first.waitFor();
    console.log('PASS', width, n, 'cards, separate shelves, search, cloud details, navigation');
  }
  await first.evaluate(el => { const strip = el.parentElement.parentElement; strip.scrollLeft = strip.scrollWidth; });
  await page.locator('[data-recent-book=book19]').waitFor();
  assert.deepEqual(await visible(), ['book19']);
  await page.evaluate(() => window.source.dispatchEvent(new Event('error')));
  await page.locator('[data-reading-alert=warning]').waitFor();
  assert.equal(await cloud.innerText(), '已断开');
  await shot('interrupted-320');
  await page.evaluate(() => window.source.dispatchEvent(new Event('ready')));
  await page.locator('[data-reading-alert=online]').waitFor();
  const before = snapshots;
  await page.context().setOffline(true);
  await page.getByRole('heading', { name: '网络已断开' }).waitFor();
  assert.equal(await nav.count(), 0);
  await shot('offline-320');
  await page.context().setOffline(false);
  await first.waitFor();
  assert(snapshots > before);
  await page.locator('[data-reading-alert=online]').waitFor();
  await checkBounds(page);
  await shot('restored-320');
  assert.deepEqual(errors, []);
  console.log('PASS last recent, stream interruption, offline pause, fresh snapshot and recovery');
} finally {
  await browser?.close();
  await dev.close();
  await rm(cacheDir, { recursive: true, force: true });
}

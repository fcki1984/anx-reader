// Run from the repository root. No Anx Cloud instance or provider is used.
import assert from 'node:assert/strict';
import { mkdir } from 'node:fs/promises';
import { resolve } from 'node:path';
import { createServer } from '../web_client/node_modules/vite/dist/node/index.js';
import { createMockState } from './cloud_browser_mock_state.mjs';

const driver = await import(process.env.PLAYWRIGHT_CORE || 'playwright-core');
const dev = await createServer({
  root: resolve('web_client'),
  logLevel: 'error',
  plugins: [
    {
      name: 'local-only',
      configResolved(config) {
        config.server.proxy = undefined;
      },
      configureServer(server) {
        // A keepalive progress write can outlive Playwright's page interception.
        server.middlewares.use('/api', (_, response) => response.end('{}'));
      },
    },
  ],
  server: { host: '127.0.0.1', port: 0, hmr: false, watch: null },
});
const out = process.env.EVIDENCE;
const state = createMockState();
const comic = {
  title: '海边来信',
  format: 'cbz',
  bookKey: 'comic',
  author: '山川',
  rating: 4.5,
  groupKey: 'group:root',
  tagKeys: ['a', 'b', 'c'],
  filePath: 'synthetic.cbz',
  fileSha256: 'v1',
  hasFile: true,
  hasCover: true,
  lastReadPosition: 'cbz:1:2:5:0',
  readingPercentage: 0.4,
  progressUpdateTimeIso: new Date(0).toISOString(),
  description: '海上升起晨雾，岛上最后的一班船还没有返航。'.repeat(10),
};
const book = { ...comic, title: '江岸', format: 'epub', bookKey: 'epub', rating: 0, author: '' };
const prefs = {
  shelf: {},
  comicPdf: { comicDefaultLayout: 'pair', comicDefaultMode: 'rtl', comicAutoFlipSeconds: 5 },
};
const errors = [],
  sent = [],
  trash = [];
let browser, origin, page;
async function mock(route) {
  const request = route.request(),
    url = new URL(request.url()),
    path = url.pathname;
  if (url.origin !== origin) {
    errors.push('external request ' + url.origin);
    return route.abort();
  }
  if (!path.startsWith('/api/')) return route.continue();
  const reply = (json) => route.fulfill({ json });
  if (path === '/api/auth/me') return reply({ deviceId: 'test', libraryId: 'test', generation: '1' });
  if (path === '/api/web/state') return state(route);
  if (path === '/api/books/comic') return reply(comic);
  if (path === '/api/books/comic/preferences') return reply({ verified: true, values: {} });
  if (path === '/api/books')
    return reply({ books: [comic, book].filter((b) => !!b.isDeleted === url.searchParams.has('deleted')) });
  if (path === '/api/books/trash') {
    const { action, books } = request.postDataJSON();
    trash.push(action);
    for (const b of [book, comic])
      if (Object.hasOwn(books, b.bookKey)) {
        b.isDeleted = action === 'trash';
        b.daysLeft = 30;
      }
    return reply({ versions: books, skipped: 0 });
  }
  if (path === '/api/tags')
    return reply({ tags: ['冒险故事'.repeat(6), '侦探', '短篇'].map((name, i) => ({ name, tagKey: 'abc'[i] })) });
  if (path === '/api/groups') return reply({ groups: [] });
  if (path === '/api/services/config')
    return reply({
      ai: { providers: [] },
      translate: {
        provider: 'custom',
        baseUrl: '',
        sourceLang: 'auto',
        targetLang: 'zh-CN',
        defaultMode: 'off',
        stackedMobile: false,
      },
      tts: { engine: 'browser', baseUrl: '', model: '', voice: '', speed: 1 },
      revision: 1,
    });
  if (path === '/api/comics/comic/manifest') return reply({ pageCount: 5 });
  if (path === '/api/comics/translation') return reply({ label: '合成视觉模型', scope: 'test-route' });
  if (path.includes('/translate/')) {
    sent.push([path, request.postDataJSON()]);
    return reply({
      bubbles: [{ text: '船来了！', source: '船が来た！', box: [0.1, 0.2, 0.5, 0.45] }, { text: '放下锚！' }],
    });
  }
  if (path.includes('/page/') || path.endsWith('/cover')) {
    return route.fulfill({
      contentType: 'image/svg+xml',
      body: '<svg xmlns="http://www.w3.org/2000/svg" width="320" height="480"><rect width="320" height="480" fill="#c6dee9"/><rect width="120" height="90" fill="#38765e"/><text x="60" y="130" font-size="24">船が来た！</text></svg>',
    });
  }
  if (path.startsWith('/api/preferences/')) {
    const name = path.split('/').at(-1);
    if (request.method() === 'PATCH') Object.assign(prefs[name], request.postDataJSON());
    return reply({ values: prefs[name] ?? {}, conflicts: [] });
  }
  if (path.endsWith('/progress')) return reply({ ...comic, ...request.postDataJSON() });
  if (path.endsWith('/opened')) return reply({ lastReadAtIso: new Date().toISOString() });
  return reply({
    records: [],
    turns: [],
    entries: [],
    items: [],
    books: [],
    notes: [],
    values: {},
    conflicts: [],
    payload: {},
  });
}
async function fresh(width) {
  await page?.close();
  page = await browser.newPage({ viewport: { width, height: 780 }, reducedMotion: 'reduce' });
  page.setDefaultTimeout(7500);
  page.on('pageerror', (e) => {
    errors.push(e.message);
    console.error(e.stack || e.message);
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
  await page.route('**/*', mock);
}
const text = (label) => page.getByText(label, { exact: true });
const title = (label) => page.getByTitle(label, { exact: true });
const snap = async (name) => {
  if (out) await page.screenshot({ path: resolve(out, name + '.png') });
};
try {
  if (out) await mkdir(out, { recursive: true });
  await dev.listen();
  origin = 'http://127.0.0.1:' + dev.httpServer.address().port;
  browser = await (driver.default ?? driver).chromium.launch({
    executablePath: process.env.CHROME,
    args: ['--disable-gpu', '--no-sandbox'],
  });
  await fresh(1100);
  await page.goto(origin + '/read/comic');
  await page.locator('[data-comic-page="3"] img').waitFor();
  await title('漫画翻译').click();
  await text('左页 · 第 3 页').click();
  await page.locator('[data-comic-translation="3"]').waitFor();
  await page.getByLabel('关闭漫画翻译').click();
  assert.equal(sent.length, 0);
  await title('开始自动翻页').click();
  await title('旋转漫画').click();
  await text('左页 · 第 3 页').click();
  const saved = page.waitForResponse(
    (r) => r.url().endsWith('/api/web/state') && r.request().method() === 'PATCH',
  );
  await text('顺时针旋转 90°').click();
  await saved;
  await title('关闭').click();
  const scan = page.locator('[data-comic-page="3"]');
  assert.equal(await page.locator('[data-comic-page]').count(), 1);
  assert(
    await scan.evaluate((el) => {
      const tile = el.getBoundingClientRect(),
        image = el.querySelector('img').getBoundingClientRect();
      return (
        tile.width > tile.height &&
        ['left', 'top', 'width', 'height'].every((k) => Math.abs(tile[k] - image[k]) < 1)
      );
    }),
  );
  await snap('01-rotate-rtl');
  await title('漫画翻译').click();
  await text('手动框选').click();
  const region = await page.locator('[data-comic-translation="3"]').boundingBox();
  await page.mouse.move(region.x + region.width * 0.75, region.y + region.height * 0.75);
  await page.mouse.down();
  await page.mouse.move(region.x + region.width * 0.25, region.y + region.height * 0.25);
  await page.mouse.up();
  await snap('02-crop-cost');
  assert.equal(sent.length, 0);
  await text('确认发送选区并翻译').click();
  await text('放下锚！').waitFor();
  assert.equal(sent[0][0], '/api/comics/comic/translate/2');
  const payload = sent[0][1];
  assert.deepEqual(payload.size, [480, 320]);
  assert.equal(payload.turns, 1);
  assert(payload.box.every((v, i) => Math.abs(v - [120, 80, 360, 240][i]) <= 1));
  assert.equal(payload.scope, 'test-route');
  await snap('03-bubble-list');
  await text('查看原图').click();
  assert.equal(await text('放下锚！').count(), 0);
  await text('查看译文').click();
  await text('放下锚！').waitFor();
  assert.equal(sent.length, 1);
  await page.getByLabel('关闭漫画翻译').click();
  await fresh(320);
  comic.lastReadPosition = 'cbz:1:3:5:0';
  prefs.comicPdf.comicDefaultLayout = 'split';
  await page.goto(origin + '/read/comic');
  await page.locator('[data-comic-page="3"][data-comic-split="right"]').waitFor();
  for (const part of ['header', 'footer'])
    assert(
      await page
        .locator(part)
        .first()
        .evaluate((el) => el.scrollWidth <= el.clientWidth + 1),
      part,
    );
  await snap('04-narrow-split');
  await title('漫画翻译').click();
  await text('确认发送整页并翻译').click();
  await text('放下锚！').waitFor();
  assert.deepEqual(sent[1][1].box, [0, 0, 480, 320]);
  await page.getByLabel('关闭漫画翻译').click();
  await title('下一页').click();
  await page.locator('[data-comic-page="3"][data-comic-split="left"]').waitFor();
  comic.fileSha256 = 'v2';
  await page.reload();
  await page.locator('[data-comic-page="3"][data-comic-split="full"] img').waitFor();
  await page.goto(origin + '/');
  const volume = page.locator('article[data-book="epub"]');
  await volume.getByText('+2', { exact: true }).waitFor();
  assert(!(await volume.innerText()).includes('★'));
  assert(!(await volume.innerText()).includes('晨雾'));
  await text('漫画').click();
  const card = page.locator('article[data-book="comic"]');
  await card.getByText('★ 4.5').waitFor();
  await card.scrollIntoViewIfNeeded();
  await snap('05-comic-grid');
  await title('切换列表').click();
  await card.getByText('+1', { exact: true }).waitFor();
  assert(
    await card.getByText(/海上升起晨雾/).evaluate((e) => e.clientHeight <= 41 && e.scrollHeight > e.clientHeight),
  );
  await snap('06-comic-list');
  await title('书籍详情').click();
  const detail = page.getByRole('dialog', { name: '书籍详情' });
  const remove = detail.locator('footer').getByText('移至回收站', { exact: true });
  await remove.scrollIntoViewIfNeeded();
  await snap('07-detail');
  await remove.click();
  const confirm = page.getByRole('dialog', { name: '移至回收站 1 本' });
  assert((await confirm.innerText()).includes(comic.title));
  await confirm.getByText('取消').click();
  assert.deepEqual(trash, []);
  await remove.click();
  await text('确认移至回收站 1 本').click();
  await card.waitFor({ state: 'detached' });
  await page.getByRole('button', { name: '回收站', exact: true }).click();
  await page.getByLabel('恢复海边来信').click();
  await text('确认恢复到书架 1 本').click();
  await text('回收站为空').waitFor();
  assert.deepEqual(trash, ['trash', 'restore']);
  await page.goto(origin + '/settings?section=appearance');
  const preview = page.getByLabel('网格显示两行简介');
  assert.equal(await preview.isChecked(), false);
  const preference = page.waitForResponse(
    (r) => r.url().endsWith('/api/preferences/shelf') && r.request().method() === 'PATCH',
  );
  await preview.click();
  await preference;
  await page.waitForFunction(() =>
    [...document.querySelectorAll('label')].some(
      (l) => l.textContent.includes('网格显示两行简介') && l.querySelector('input')?.checked,
    ),
  );
  await fresh(1100);
  await page.goto(origin + '/');
  await title('切换网格').click();
  const summary = page.locator('article[data-book="epub"]').getByText(/海上升起晨雾/);
  await summary.waitFor();
  await title('切换列表').waitFor();
  assert(await summary.evaluate((e) => e.clientHeight <= 41 && e.scrollHeight > e.clientHeight));
  await snap('08-description-setting');
  assert.deepEqual(errors, []);
  assert.equal(sent.length, 2);
  console.log(
    'PASS synthetic comic rotation, RTL split, scoped translation, edition change, shelf details, cancellation and recovery',
  );
} catch (error) {
  if (page) {
    console.error((await page.locator('body').innerText()).slice(0, 1000));
    await snap('failure');
  }
  throw error;
} finally {
  await browser?.close();
  await dev.close();
}

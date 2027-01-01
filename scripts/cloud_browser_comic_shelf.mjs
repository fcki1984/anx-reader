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
  deleteHlc: '000000000000000-0000-',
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
    const versions = {};
    for (const b of [book, comic])
      if (Object.hasOwn(books, b.bookKey)) {
        assert.equal(books[b.bookKey], b.deleteHlc);
        b.isDeleted = action === 'trash';
        b.daysLeft = 30;
        b.deleteHlc = String(trash.length).padStart(15, '0') + '-0000-test';
        versions[b.bookKey] = b.deleteHlc;
      }
    return reply({ versions, skipped: 0 });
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
  if (path.includes('/page/') && comic.fileSha256 === 'strip') {
    const n = Number(path.split('/').at(-1)) + 1;
    const color = ['#d4dfcb', '#f0dbc1', '#cae2ef', '#ece7d7', '#ead4d0'][n - 1];
    return route.fulfill({
      contentType: 'image/svg+xml',
      body: `<svg xmlns="http://www.w3.org/2000/svg" width="320" height="240">
        <rect width="320" height="240" fill="${color}" stroke="#273833" stroke-width="8"/>
        <circle cx="238" cy="68" r="36" fill="#faf8e6"/>
        <path d="M5 235V195L100 105L152 144L202 120L315 200V235Z" fill="#315c57"/>
        <text x="35" y="94" fill="#213a35" font-size="32">原图 ${n}</text>
      </svg>`,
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
  assert.deepEqual(await detail.locator('footer > *').allTextContents(), [
    '移至回收站',
    '下载原件',
    '打开阅读',
    '保存修改',
  ]);
  assert(await detail.evaluate((el) => el.scrollWidth <= el.clientWidth));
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
  const bookActions = page.locator('dialog[aria-label="书籍详情"] footer');
  await page.locator('article[data-book="epub"]').getByTitle('书籍详情').click();
  for (const width of [1100, 320]) {
    await page.setViewportSize({ width, height: 780 });
    await bookActions.scrollIntoViewIfNeeded();
    assert.deepEqual(await bookActions.locator(':scope > *').allTextContents(), [
      '移至回收站',
      '下载原件',
      '另存新版',
      '打开阅读',
      '保存修改',
    ]);
    const metrics = await bookActions.evaluate((el) => ({
      rows: new Set([...el.children].map((c) => c.getBoundingClientRect().top)).size,
      overflow: el.closest('dialog').scrollWidth - el.closest('dialog').clientWidth,
    }));
    assert.equal(metrics.overflow, 0);
    if (width > 320) assert.equal(metrics.rows, 1);
    await snap('08-book-detail-' + width);
  }
  console.log('PASS book detail 5 actions on one desktop row, 320px wrap, comic edition restriction');
  assert.deepEqual(errors, []);
  assert.equal(sent.length, 2);
  // Several scans share the screen. The reading bookmark remains on the
  // sliver above the intended image, even while the rotation controls are up.
  Object.assign(prefs.comicPdf, { comicDefaultMode: 'strip', comicDefaultWidth: 100 });
  Object.assign(comic, { fileSha256: 'strip', lastReadPosition: 'cbz:1:1:5:700000' });
  await fresh(320);
  await page.goto(origin + '/read/comic');
  const tile = (n) => page.locator(`[data-comic-page="${n}"]`);
  const pageButton = (n) => page.getByLabel(`选择第 ${n} 页原图`, { exact: true });
  const viewport = page.getByTestId('comic-viewport');
  await tile(4).locator('img').waitFor();
  await page.waitForFunction(() => document.querySelector('[data-comic-page="4"] img')?.naturalWidth > 0);
  await page.waitForFunction(() => document.querySelector('[data-testid="comic-viewport"]').scrollTop > 150);
  for (const tool of ['旋转漫画', '漫画翻译']) {
    assert.equal(await title(tool).count(), 1);
    assert(
      await title(tool).evaluate((b) => b.closest('header') && b.getBoundingClientRect().x >= innerWidth - 80),
    );
  }
  await snap('09-strip-toolbar');
  await viewport.click({ position: { x: 150, y: 380 } });
  await title('旋转漫画').waitFor({ state: 'detached' });
  assert.equal(await title('漫画翻译').count(), 0);
  await viewport.click({ position: { x: 150, y: 380 } });
  await title('旋转漫画').click();
  assert.equal(await pageButton(3).getAttribute('aria-pressed'), 'true');
  await snap('10-strip-selected');
  await pageButton(2).click();
  await viewport.evaluate((el) => {
    el.scrollTop += 35;
  });
  await page.waitForTimeout(100);
  assert.equal(await pageButton(2).getAttribute('aria-pressed'), 'true');
  const before = await tile(2).boundingBox();
  const focus = (Math.max(48, before.y) + before.y + before.height) / 2;
  const fraction = (focus - before.y) / before.height;
  await text('顺时针旋转 90°').click();
  await page.waitForFunction(() => document.querySelector('[data-comic-page="2"]').offsetHeight > 400);
  const after = await tile(2).boundingBox();
  assert(Math.abs(focus - after.y - after.height * fraction) <= 1, JSON.stringify({ before, after, focus }));
  assert.equal(await pageButton(2).getAttribute('aria-pressed'), 'true');
  assert.equal(
    await tile(3)
      .locator('img')
      .evaluate((el) => el.style.transform),
    '',
  );
  assert.equal(
    await tile(1)
      .locator('img')
      .evaluate((el) => el.style.transform),
    '',
  );
  await snap('11-strip-rotated');
  await viewport.evaluate((el) => {
    el.scrollTop += 500;
  });
  await page.waitForTimeout(100);
  assert((await page.locator('aside [role="status"]').innerText()).includes('第 2 页'));
  await title('定位到选中原图').click();
  await page.waitForFunction(() => {
    const rect = document.querySelector('[data-comic-page="2"]')?.getBoundingClientRect();
    return rect && rect.y > 48 && rect.bottom < innerHeight - 80;
  });
  await text('恢复原图方向').click();
  await title('漫画翻译').click();
  await page.locator('[data-comic-translation="2"]').waitFor();
  await pageButton(3).click();
  await page.locator('[data-comic-translation="3"]').waitFor();
  assert.equal(sent.length, 2);
  await snap('12-strip-translation');
  await text('确认发送整页并翻译').click();
  await text('放下锚！').waitFor();
  assert.equal(sent.at(-1)[0], '/api/comics/comic/translate/2');
  assert.equal(sent.at(-1)[1].sha, 'strip');
  await page.getByLabel('关闭漫画翻译').click();
  assert.equal(sent.length, 3);
  await title('旋转漫画').click();
  await pageButton(3).click();
  await text('顺时针旋转 90°').click();
  await page.waitForFunction(() => document.querySelector('[data-comic-page="3"]').offsetHeight > 400);
  const selection = await tile(3).boundingBox();
  page.once('dialog', (dialog) => dialog.dismiss());
  await text('应用到全书').click();
  assert.equal(
    await tile(2)
      .locator('img')
      .evaluate((el) => el.style.transform),
    '',
  );
  page.once('dialog', (dialog) => dialog.accept());
  await text('应用到全书').click();
  await page.waitForFunction(() => document.querySelector('[data-comic-page="2"]').offsetHeight > 400);
  assert.equal(await pageButton(3).getAttribute('aria-pressed'), 'true');
  assert(Math.abs((await tile(3).boundingBox()).y - selection.y) <= 1);
  await snap('13-strip-all');
  await text('撤销全书旋转').click();
  await page.waitForFunction(() => document.querySelector('[data-comic-page="2"]').offsetHeight < 400);
  assert.equal(await tile(2).locator('img').evaluate((el) => el.style.transform), '');
  assert.match(await tile(3).locator('img').evaluate((el) => el.style.transform), /90deg/);
  await title('高清原图').click();
  await page.locator('[data-comic-original="3"]').waitFor();
  await pageButton(2).click();
  await page.locator('[data-comic-original="2"]').waitFor();
  assert.equal(await pageButton(2).getAttribute('aria-pressed'), 'true');
  await snap('14-strip-original');
  await page.getByLabel('关闭高清原图').click();
  assert.equal(sent.length, 3);
  await fresh(1160);
  const { checkConversationReading } = await import('./cloud_browser_conversation_reading.mjs');
  await checkConversationReading({ page, origin, book, comic, snap });
  assert.equal(sent.length, 3);
  assert.deepEqual(errors, []);
  console.log(
    'PASS 320px strip toolbar, sliver skipped, tap and scroll lock, rotation anchor, return by thumbnail, explicit translation target, whole-book cancel, confirm and undo, strip original',
  );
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

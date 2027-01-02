// Only run from cabinet_routes_test.dart against a disposable loopback library.
import { createServer } from '../web_client/node_modules/vite/dist/node/index.js';
import assert from 'node:assert/strict';
import { mkdir, mkdtemp, rm } from 'node:fs/promises';
import { tmpdir } from 'node:os';
import { resolve } from 'node:path';
import { comic, readingLocation, until } from './cloud_browser_reader_fixture.mjs';
import { makeEpub } from './cloud_browser_epub_fixture.mjs';

const { chromium, webkit } = await import(process.env.PLAYWRIGHT || 'playwright-core');
const port = Number(process.env.ANX_SYNTHETIC_PORT);
assert(Number.isInteger(port) && port > 0 && port < 65536);
const password = process.env.ANX_SYNTHETIC_PASSWORD;
assert(password);
const cacheDir = await mkdtemp(resolve(tmpdir(), 'anx-cabinet-vite-'));
const dev = await createServer({
  cacheDir,
  root: resolve('../web_client'),
  server: {
    host: '127.0.0.1',
    port: 0,
    hmr: false,
    watch: null,
    proxy: { '/api': { target: 'http://127.0.0.1:' + port } },
  },
  logLevel: 'error',
});
const out = process.env.EVIDENCE;
const errors = [],
  pages = [];
let browser;
try {
  await dev.listen();
  if (out) await mkdir(out, { recursive: true });
  const origin = 'http://127.0.0.1:' + dev.httpServer.address().port;
  const kit = process.env.ENGINE === 'webkit';
  browser = await (kit ? webkit : chromium).launch({
    executablePath: process.env.CHROME,
    ...(kit
      ? {}
      : { args: ['--disable-gpu', '--no-sandbox', '--host-resolver-rules=MAP * ~NOTFOUND, EXCLUDE 127.0.0.1'] }),
  });
  console.log(kit ? 'WebKit' : 'Chromium', browser.version());
  const button = (page, name) => page.getByRole('button', { name, exact: true });
  const click = (page, name) => button(page, name).click();
  const dialog = (page, name) => page.getByRole('dialog', { name, exact: true });
  const box = (page, name) => page.getByRole('checkbox', { name, exact: true });
  const tabs = (page) => page.getByRole('group', { name: '书柜', exact: true });
  const tab = (page, name) => click(tabs(page), name);
  const title = (page, name) => page.getByRole('heading', { name, exact: true });
  const book = (page, key) => page.locator('article[data-book="' + key + '"]');
  const keys = (page) =>
    page.locator('article[data-book]').evaluateAll((nodes) => nodes.map((n) => n.dataset.book));
  const expectKeys = async (page, expected) =>
    until(
      'visible books ' + expected.join(','),
      async () => JSON.stringify((await keys(page)).sort()) === JSON.stringify([...expected].sort()),
      8000,
    );
  const recents = (page, count) =>
    until('recent books ' + count, async () => (await page.locator('[data-recent-book]').count()) === count, 8000);
  async function snapshot(page, name) {
    await page.evaluate(() => document.fonts.ready);
    assert.deepEqual(
      await page.evaluate(() =>
        [...document.querySelectorAll('main,main>div,dialog[open],article[data-book],button[data-series]')]
          .filter((el) => el.scrollWidth > el.clientWidth + 2)
          .map((el) => [el.tagName, el.clientWidth, el.scrollWidth]),
      ),
      [],
    );
    if (out) await page.screenshot({ path: resolve(out, name + '.png') });
  }
  async function equalGrid(page, name) {
    await snapshot(page, name);
    const sizes = await page
      .locator('article[data-book],button[data-series]')
      .evaluateAll((nodes) => nodes.map((n) => n.getBoundingClientRect().height));
    assert(sizes.length > 1, name);
    assert(Math.max(...sizes) - Math.min(...sizes) <= 1, name + ' unequal heights ' + sizes);
  }
  async function open(width) {
    const page = await browser.newPage({ viewport: { width, height: 860 }, locale: 'zh-CN' });
    pages.push(page);
    page.setDefaultTimeout(9500);
    page.on('pageerror', (e) => errors.push(e.message));
    page.on('response', (r) => {
      if (r.status() >= 400 && !r.url().includes('/api/')) console.error(r.status(), r.url());
    });
    page.on('console', (message) => {
      if (message.type() === 'error') console.error(message.text().slice(0, 320));
    });
    const logged = await page.request.post(origin + '/api/auth/login', {
      headers: { Origin: origin, 'X-Anx-Client': 'web' },
      data: { password, mode: 'web' },
    });
    assert.equal(logged.status(), 200);
    const visit = await logged.json();
    const headers = {
      Origin: origin,
      'X-Anx-Client': 'web',
      'X-Anx-Device': visit.deviceId,
      'X-Anx-Library': visit.libraryId,
      'X-Anx-Generation': visit.generation,
    };
    await page.route('**/*', (route) =>
      new URL(route.request().url()).origin === origin ? route.continue() : route.abort(),
    );
    return { page, headers };
  }
  async function create(page, name, titles = [], folder = false) {
    if (folder) await click(page, '建文件夹');
    else await tab(page, '新书柜');
    await page.getByLabel(folder ? '丛书文件夹名称' : '书柜名称', { exact: true }).fill(name);
    await click(page, '创建');
    const picker = dialog(page, name + ' · 选书');
    await picker.waitFor();
    for (const t of titles) await box(picker, t).check();
    await click(picker, '完成');
    await picker.waitFor({ state: 'hidden' });
    await title(page, name).waitFor();
  }
  async function setCount(page, value) {
    const saved = page.waitForResponse(
      (r) =>
        r.request().method() === 'PATCH' &&
        r.url().endsWith('/api/preferences/shelf') &&
        'webShelfRecentCount' in r.request().postDataJSON(),
    );
    await page.getByLabel('最近阅读显示数量', { exact: true }).fill(value);
    assert.equal((await saved).status(), 200);
  }
  const { page: p, headers } = await open(1360);
  const names = [
    '海边来信',
    '听雨',
    '自然观察手册 · 长标题草木与飞鸟的四季变迁和它们生活的海岛',
    '山海笔记',
    '岛屿散步指南',
  ];
  const comicNames = ['归途 第一卷', '归途 第二卷', '群山之间的最后一班列车'];
  async function importFixture(name, content, format, index) {
    const result = await p.request.post(origin + '/api/books/import', {
      headers: { ...headers, 'X-Filename': encodeURIComponent(name + '.' + format) },
      data: content,
    });
    assert.equal(result.status(), 201, await result.text());
    const row = await result.json();
    const updated = await p.request.patch(origin + '/api/books/' + encodeURIComponent(row.bookKey) + '/progress', {
      headers,
      data: {
        lastReadPosition: format === 'cbz' ? 'cbz:1:1:2:0' : '',
        readingPercentage: 0.1 + index / 10,
        fileSha256: row.fileSha256,
      },
    });
    assert.equal(updated.status(), 200, await updated.text());
    if (index === 2) {
      const details = await p.request.patch(origin + '/api/books/' + encodeURIComponent(row.bookKey), {
        headers,
        data: {
          metaHlc: row.metaHlc,
          author: '云帆和青屿工作室',
          description: '一段足够长的简介。'.repeat(60),
          rating: 4.5,
        },
      });
      assert.equal(details.status(), 200, await details.text());
    }
    return row.bookKey;
  }
  const books = [],
    comics = [];
  for (const [i, name] of names.entries())
    books.push(await importFixture(name, makeEpub('渡口潮声 · ' + name, '', name), 'epub', i));
  for (const [i, name] of comicNames.entries()) {
    const zip = comic();
    zip.writeUInt16LE(1, zip.length - 2);
    comics.push(await importFixture(name, Buffer.concat([zip, Buffer.from([i])]), 'cbz', i));
  }
  const [a, b, c, d, e] = books;
  await p.goto(origin);
  await expectKeys(p, books);
  await recents(p, 5);
  await equalGrid(p, '01-grid-wide');
  await click(p, '设置最近阅读数量');
  const recentDialog = dialog(p, '设置最近阅读数量');
  await recentDialog.getByLabel('最近阅读显示数量').fill('-1');
  await click(recentDialog, '完成');
  assert(await recentDialog.isVisible());
  await recentDialog.getByRole('alert').waitFor();
  await setCount(p, '2');
  await click(p, '完成');
  await recents(p, 2);
  await click(p, '漫画');
  await expectKeys(p, comics);
  await recents(p, 2);
  for (const width of [1360, 820, 390, 320]) {
    await p.setViewportSize({ width, height: 860 });
    await equalGrid(p, '02-comics-' + width);
  }
  await click(p, '向后浏览最近阅读');
  await click(p, '设置最近阅读数量');
  await setCount(p, '0');
  await click(p, '完成');
  await recents(p, 0);
  await p.goto(origin + '/settings');
  await click(p, '外观');
  const qty = p.getByLabel('最近阅读显示数量', { exact: true });
  await qty.waitFor();
  assert.equal(await qty.inputValue(), '0');
  await setCount(p, '');
  await qty.scrollIntoViewIfNeeded();
  await snapshot(p, '03-settings-320');
  await p.goto(origin);
  await expectKeys(p, books);
  // One phone viewport plus the two neighbouring virtual pages are mounted.
  await recents(p, 3);
  assert.match(await button(p, '设置最近阅读数量').innerText(), /5 本/);
  await equalGrid(p, '04-grid-320');
  await p.setViewportSize({ width: 1360, height: 860 });
  await click(p, '书架管理');
  await click(p, '新建文件夹');
  const classic = dialog(p, '新建文件夹');
  await classic.getByLabel('文件夹名', { exact: true }).fill('保留的传统文件夹');
  await box(classic, names[0]).check();
  await click(classic, '保存');
  await button(p, '打开文件夹 保留的传统文件夹，1 本').waitFor();
  await click(p, '书柜');
  await tab(p, '未分柜');
  await expectKeys(p, books);
  await recents(p, 0);
  await tab(p, '全部');
  await recents(p, 5);
  console.log(
    'PASS real books/comics, mixed metadata equal-height grids, phone paging, quantity 2/0/blank and settings recovery',
  );

  await create(p, '自然与旅行', [names[0], names[1], names[2]]);
  await expectKeys(p, [a, b, c]);
  await create(p, '海岸文丛', [names[0], names[1]], true);
  await expectKeys(p, [a, b]);
  await click(p, '手动排序');
  const sorting = dialog(p, '手动排序');
  const original = await keys(p);
  await sorting.locator('li').first().getByLabel('后移', { exact: true }).click();
  await click(sorting, '保存顺序');
  await sorting.waitFor({ state: 'hidden' });
  await until('manual volume order', async () => (await keys(p))[0] === original[1]);
  await click(p, '重命名文件夹');
  await p.getByLabel('丛书文件夹名称', { exact: true }).fill('海岸全辑');
  await click(p, '保存');
  await title(p, '海岸全辑').waitFor();
  await p.reload();
  await title(p, '海岸全辑').waitFor();
  assert.deepEqual(await keys(p), [original[1], original[0]]);
  await click(book(p, a), '打开' + names[0]);
  await p.waitForFunction(readingLocation);
  await click(p, '更多阅读操作');
  await click(p, '书籍详情');
  const readingDetails = dialog(p, '书籍详情');
  await click(readingDetails, '放入书柜');
  const readingPicker = dialog(p, '放入书柜');
  await box(readingPicker, '自然与旅行').waitFor();
  assert(await box(readingPicker, '自然与旅行').isChecked());
  await click(readingPicker, '完成');
  await click(readingDetails, '关闭');
  await click(p, '返回书架');
  await title(p, '海岸全辑').waitFor();
  await expectKeys(p, [a, b]);
  await p.locator('button').filter({ hasText: '自然与旅行' }).last().click();
  await expectKeys(p, [c]);
  await equalGrid(p, '05-series-and-book');
  await p.getByLabel('在当前书架搜书名或作者').fill('海边');
  await expectKeys(p, [a]);
  assert.match(await book(p, a).innerText(), /海岸全辑/);
  await click(p, '清除筛选');
  await create(p, '复读', [names[0], names[3]]);
  await create(p, '第二辑', [names[0]], true);
  await expectKeys(p, [a]);
  await tab(p, '自然与旅行');
  await click(p, '打开丛书文件夹 海岸全辑，2 本');
  await expectKeys(p, [a, b]);
  await snapshot(p, '06-members-wide');
  await p.reload();
  await title(p, '海岸全辑').waitFor();
  await p.goBack();
  await expectKeys(p, [c]);
  await click(p, '打开丛书文件夹 海岸全辑，2 本');
  await expectKeys(p, [a, b]);
  await p.goBack();
  await expectKeys(p, [c]);
  await p.goForward();
  await expectKeys(p, [a, b]);
  console.log(
    'PASS independent series, manual order, rename, reload, reading and returning, filters find books inside a series',
  );

  const { page: q } = await open(320);
  await q.goto(origin);
  await title(q, '海岸全辑').waitFor();
  await expectKeys(q, [a, b]);
  await click(q, '选书');
  const stale = dialog(q, '海岸全辑 · 选书');
  await box(stale, names[4]).check();
  await click(p, '选书');
  const chosen = dialog(p, '海岸全辑 · 选书');
  await box(chosen, names[1]).uncheck();
  await click(chosen, '完成');
  await expectKeys(p, [a]);
  await click(stale, '完成');
  await stale.getByRole('alert').waitFor();
  await snapshot(q, '07-stale-320');
  await click(stale, '关闭');
  await expectKeys(q, [a]);
  await click(p, '解散文件夹');
  await click(p, '确认解散');
  await expectKeys(p, [a, b, c]);
  await expectKeys(q, [a, b, c]);
  await tab(q, '复读');
  await click(q, '打开丛书文件夹 第二辑，1 本');
  await expectKeys(q, [a]);
  await click(book(q, a), '将《' + names[0] + '》放入书柜');
  const place = dialog(q, '放入书柜');
  assert(await box(place, '复读').isChecked());
  assert(await box(place, '自然与旅行').isChecked());
  await snapshot(q, '08-picker-320');
  await box(place, '自然与旅行').uncheck();
  await click(place, '完成');
  await expectKeys(p, [b, c]);
  await expectKeys(q, [a]);
  await click(book(q, a), '将《' + names[0] + '》放入书柜');
  await place.getByLabel('复读中的位置').selectOption({ label: '柜内根目录' });
  await click(place, '完成');
  await expectKeys(q, []);
  await tab(q, '复读');
  await expectKeys(q, [a, d]);
  await click(book(q, a), '将《' + names[0] + '》放入书柜');
  await place.getByLabel('复读中的位置').selectOption({ label: '第二辑' });
  await click(place, '完成');
  await expectKeys(q, [d]);
  await tab(q, '未分柜');
  await expectKeys(q, [e]);
  await tab(q, '全部');
  await expectKeys(q, books);
  await click(q, '书架管理');
  await click(q, '批量整理');
  await click(q, '选择' + names[0]);
  await click(q, '选择' + names[4]);
  await click(q, '放入书柜');
  assert(await box(place, '复读').evaluate((node) => node.indeterminate));
  await box(place, '复读').check();
  await box(place, '自然与旅行').check();
  await click(place, '完成');
  await expectKeys(p, [a, b, c, e]);
  await tab(q, '复读');
  await expectKeys(q, [d, e]);
  await button(q, '打开丛书文件夹 第二辑，1 本').waitFor();
  await equalGrid(q, '09-multi-320');
  console.log(
    'PASS two independent profiles, stale modal rejection, live membership updates, root fallback, unfiled, multi-select and preserved mixed positions',
  );

  await tab(p, '全部');
  await click(p, '列表');
  await p.setViewportSize({ width: 320, height: 780 });
  await snapshot(p, '09-list-320');
  await p.setViewportSize({ width: 1360, height: 860 });
  await button(p, '打开文件夹 保留的传统文件夹，1 本').waitFor();
  await click(p, '打开文件夹 保留的传统文件夹，1 本');
  await click(book(p, a), '放入书柜');
  const picker = dialog(p, '放入书柜');
  await click(picker, '新书柜');
  await p.getByLabel('书柜名称', { exact: true }).fill('研读');
  await click(p, '创建');
  await box(picker, '研读').waitFor();
  assert(await box(picker, '研读').isChecked());
  await click(picker, '完成');
  await click(book(p, a), names[0] + '的详情');
  const detail = dialog(p, '书籍详情');
  await click(detail, '放入书柜');
  await picker.waitFor();
  await p.keyboard.press('Escape');
  await picker.waitFor({ state: 'hidden' });
  assert(await detail.isVisible());
  await click(detail, '关闭');
  await click(p, '返回书架');
  await p.getByLabel('在当前书架搜书名或作者').fill(names[3]);
  await p.keyboard.press('Enter');
  const search = dialog(p, '全库搜索');
  await click(search, '将《' + names[3] + '》放入书柜');
  await box(picker, '研读').check();
  await click(picker, '完成');
  await click(search, '关闭全库搜索');
  await click(p, '清除筛选');
  await click(p, '书柜');
  await tab(p, '研读');
  await expectKeys(p, [a, d]);
  await click(p, '重命名书柜');
  const rename = p.getByLabel('书柜名称', { exact: true });
  await rename.fill('复读');
  await click(p, '保存');
  await dialog(p, '重命名书柜').getByRole('alert').waitFor();
  await rename.fill('新书与旧书');
  await click(p, '保存');
  await title(p, '新书与旧书').waitFor();
  await click(p, '移除书柜');
  await click(p, '确认移除');
  await expectKeys(p, books);
  await tab(p, '复读');
  await click(p, '打开丛书文件夹 第二辑，1 本');
  const added = p.waitForResponse((r) => r.request().method() === 'POST' && r.url().includes('/api/books/import'));
  await p
    .locator('input[type=file]')
    .first()
    .setInputFiles({
      name: '柜内新书.epub',
      mimeType: 'application/epub+zip',
      buffer: makeEpub('柜内新书', '', '柜内新书'),
    });
  const response = await added;
  assert.equal(response.status(), 201);
  const imported = (await response.json()).bookKey;
  await expectKeys(p, [a, imported]);
  await click(p, '书架管理');
  await click(p, '批量整理');
  await click(p, '选择' + names[0]);
  await click(p, '移至回收站');
  await click(p, '确认移至回收站 1 本');
  await expectKeys(p, [imported]);
  await click(p, '回收站');
  await click(p, '恢复' + names[0]);
  await click(p, '确认恢复到书架 1 本');
  await p.getByText('回收站为空', { exact: true }).waitFor();
  await click(p, '返回书架');
  await expectKeys(p, [a, imported]);
  await click(p, '漫画');
  await expectKeys(p, comics);
  await create(p, '复读', [comicNames[0], comicNames[1]]);
  await create(p, '第一辑', [comicNames[1]], true);
  await expectKeys(p, [comics[1]]);
  await click(p, '书籍');
  await expectKeys(p, [a, imported]);
  await click(p, '漫画');
  await expectKeys(p, [comics[1]]);
  await snapshot(p, '10-comic-series');
  await click(p, '书籍');
  await click(p, '网格');
  await button(p, '打开文件夹 保留的传统文件夹，1 本').waitFor();
  await click(p, '书柜');
  await tab(p, '全部');
  await expectKeys(p, [...books, imported]);
  console.log(
    'PASS book detail and search actions, duplicate names, direct cabinet import, trash restore and independent comic locations',
  );
  const style = await p.request.patch(origin + '/api/preferences/shelf', {
    headers,
    data: {
      bookCoverWidth: 80,
      webShelfGridDescription: true,
      webShelfCabinetMode: true,
      webShelfBookCabinet: null,
    },
  });
  assert.equal(style.status(), 200);
  await p.reload();
  await expectKeys(p, [...books, imported]);
  for (const width of [320, 390, 600, 820, 1360]) {
    await p.setViewportSize({ width, height: 860 });
    await equalGrid(p, '11-minimum-' + width);
    const longBook = book(p, c);
    const label = longBook.getByText(/一段足够长的简介/);
    await label.waitFor();
    assert(await label.evaluate((node) => node.clientHeight <= 41 && node.scrollHeight > node.clientHeight));
    await click(longBook, '将《' + names[2] + '》放入书柜');
    await box(picker, '自然与旅行').waitFor();
    await click(picker, '完成');
  }
  await q.setViewportSize({ width: 320, height: 710 });
  const longName = '山海 · 超长书柜名称'.repeat(7);
  await create(q, longName);
  await snapshot(q, '12-long-name');
  const plus = await button(tabs(q), '新书柜').boundingBox();
  assert(plus && plus.x + plus.width <= 320);
  await click(q, '移除书柜');
  await click(q, '确认移除');
  assert.deepEqual(errors, []);
  console.log(
    'PASS classic folder preserved, minimum cover sizes and descriptions across five widths, long cabinet names and visible create button',
  );
} catch (error) {
  for (const [i, page] of pages.entries()) {
    console.error(
      (
        await page
          .locator('body')
          .innerText()
          .catch(() => '')
      ).slice(0, 1200),
    );
    if (out) await page.screenshot({ path: resolve(out, 'failure-' + i + '.png') }).catch(() => {});
  }
  console.error(errors);
  throw error;
} finally {
  await browser?.close();
  await dev.close();
  await rm(cacheDir, { recursive: true, force: true });
}

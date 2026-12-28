// Launched by test/service/cloud_note_preferences_test.dart with its disposable hub.
import assert from 'node:assert/strict';
import { writeFile, readFile } from 'node:fs/promises';
import { resolve } from 'node:path';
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
  const writes = [],
    resources = [];
  page.on('request', (req) => {
    const loc = new URL(req.url());
    if (loc.pathname === '/api/preferences/notes' && req.method() === 'PATCH')
      writes.push(req.postDataJSON());
    if (loc.pathname.startsWith('/api/assets/font/') || loc.pathname.startsWith('/excerpt-card/'))
      resources.push(loc);
  });
  await page.addInitScript(() => {
    window.addEventListener('message', (e) => {
      const msg = e.data;
      if (msg?.name === 'onSetToc') window.chapterRows = msg.data;
      if (msg?.method === '__anxThoughts') window.countsVisible = msg.args[2];
    });
  });
  await page.goto(url);
  const input = page.locator('input[type=password]');
  await input.fill(process.env.ANX_TEMP_PASSWORD);
  await input.press('Enter');
  await page.getByText('shared', { exact: true }).first().waitFor();
  const book = await page.evaluate(
    async () => (await (await import('/src/api/client.ts')).api.listBooks()).books[0],
  );
  const notes = url + 'notes';
  const label = (name) => page.getByLabel(name, { exact: true });
  const read = () =>
    page.evaluate(async () =>
      (await import('/src/api/client.ts')).requestJson('/api/preferences/values/notes'),
    );
  const ready = async () =>
    page.waitForFunction(
      () =>
        !Array.from(document.querySelectorAll('button')).find((b) => b.textContent === '下载 PNG')?.disabled,
    );
  const card = async () => {
    await page.getByTitle('生成摘录分享卡').first().click();
    await button('下载 PNG').waitFor();
    await ready();
  };
  const change = async (action) => {
    const response = page.waitForResponse(
      (r) => r.request().method() === 'PATCH' && r.url().includes('/preferences/notes'),
    );
    const [result] = await Promise.all([response, action()]);
    assert.equal(result.status(), 200);
  };
  const choose = (key, value) => change(() => label(key).selectOption(value));
  await page.goto(notes);
  await page.getByTitle('生成摘录分享卡').first().waitFor();
  if (process.env.ANX_PHASE === 'conflict') {
    await card();
    const share = page.getByRole('dialog', { name: '摘录分享卡' });
    await share.getByRole('button', { name: '核对笔记设置（1 项冲突）' }).click();
    const review = page.getByRole('dialog', { name: '核对笔记设置' });
    await review.getByRole('heading', { name: '摘录模板' }).waitFor();
    assert.equal(await review.getByRole('button', { name: /^使用版本/ }).count(), 2);
    await page.keyboard.press('Escape');
    await review.waitFor({ state: 'hidden' });
    await share.waitFor();
    assert(await label('摘录模板').isDisabled());
    await choose('摘录配色', '1');
    assert.deepEqual((await read()).conflicts, ['excerptShareTemplate']);
    assert.deepEqual(writes, [{ excerptShareColorIndex: 1 }]);
    console.log('PASS offline template conflict remains and unrelated palette is editable');
  } else {
    await button('筛选与排序').click();
    assert.equal(await label('笔记布局').inputValue(), 'journal');
    assert.equal(await label('排序方式').inputValue(), 'cfi');
    assert.match(await page.locator('article').first().innerText(), /Excerpt 1/);
    await card();
    const settings = async () =>
      Promise.all(['模板', '字体', '配色', '背景'].map((k) => label('摘录' + k).inputValue()));
    assert.deepEqual(await settings(), ['3', '1', '5', '7']);
    assert(resources.some((r) => r.pathname.endsWith('/bg7.jpg')));
    assert(!resources.some((r) => r.pathname.endsWith('.otf')));
    assert.deepEqual(writes, []);
    const image = () => page.locator('canvas[role=img]').evaluate((c) => c.toDataURL());
    let last = await image();
    for (const n of [0, 1, 2, 3, 4, 5, 6, 7, 2]) {
      await choose('摘录背景', String(n));
      await ready();
      const next = await image();
      assert.notEqual(next.slice(-10000), last.slice(-10000));
      last = next;
    }
    await choose('摘录模板', '2');
    await choose('摘录配色', '3');
    await choose('摘录字体', '0');
    await ready();
    assert(resources.some((r) => r.pathname.endsWith('/SourceHanSerifSC-Regular.otf')));
    await choose('摘录字体', { label: 'CloudSample.otf' });
    await ready();
    assert(!resources.some((r) => r.pathname.endsWith('/Unused.otf')));
    const cloud = resources.find((r) => r.pathname.endsWith('/CloudSample.otf'));
    assert(cloud?.searchParams.get('libraryId') && cloud.searchParams.get('generation'));
    assert(
      await page.evaluate(() =>
        [...document.fonts].some((f) => f.family.startsWith('AnxExcerpt') && f.status === 'loaded'),
      ),
    );
    const download = async (b) => {
      const wait = page.waitForEvent('download');
      await b.click();
      return readFile(await (await wait).path());
    };
    const png = await download(button('下载 PNG'));
    assert.equal(png.readUInt32BE(16), 960);
    await button('关闭').last().click();
    assert(!(await page.evaluate(() => [...document.fonts].some((f) => f.family.startsWith('AnxExcerpt')))));
    console.log('PASS native share choices, 7 textures, bundled + scoped custom face, 960px PNG, cleanup');
    await choose('笔记布局', 'compact');
    await choose('排序方式', 'createdTime');
    await change(() => button('升序').click());
    await page.waitForFunction(() => document.querySelector('article')?.textContent.includes('Excerpt 2'));
    await button('导出').click();
    assert.equal(await label('导出排序').inputValue(), 'createdTime');
    const merge = page.getByLabel(/合并章节标题/);
    assert(!(await merge.isChecked()));
    await choose('导出排序', 'cfi');
    await change(() => page.getByRole('dialog').getByText('降序', { exact: true }).click());
    await change(() => merge.click());
    const md = (await download(page.getByTestId('notes-export-md'))).toString();
    assert(md.indexOf('Excerpt 1') >= 0 && md.indexOf('Excerpt 1') < md.indexOf('Excerpt 2'));
    assert.equal(md.match(/Shared chapter/g)?.length, 1);
    const count = writes.length;
    await page.reload();
    await button('筛选与排序').click();
    await page.getByTitle('生成摘录分享卡').first().waitFor();
    assert.equal(await label('笔记布局').inputValue(), 'compact');
    assert.equal(await label('排序方式').inputValue(), 'createdTime');
    await card();
    assert.equal(await label('摘录字体').locator('option:checked').innerText(), 'CloudSample.otf');
    assert.equal(writes.length, count);
    assert(writes.every((p) => Object.keys(p).length === 1 && !JSON.stringify(p).includes('.otf')));
    console.log(
      'PASS native view order, separate Markdown export order and headings, reload no implicit writes',
    );
    // A selected but unavailable font is never replaced in the register.
    await page.route('**/api/assets/font/CloudSample.otf*', (r) => r.abort());
    await page.reload();
    await card();
    await page.getByText(/已保留原选择/).waitFor();
    assert.equal(writes.length, count);
    await page.unroute('**/api/assets/font/CloudSample.otf*');
    console.log('PASS unavailable cloud font leaves the saved choice intact');
    await page.goto(url + 'read/' + encodeURIComponent(book.bookKey));
    await page.waitForFunction(
      () =>
        window.chapterRows?.length && document.querySelector('iframe')?.contentWindow.countsVisible === false,
    );
    // Use a real range from the displayed page. A chapter-only CFI must
    // never produce an extra body marker at the same physical location.
    await page.evaluate(async (key) => {
      const view = document.querySelector('iframe').contentWindow.reader.view;
      const { doc, index } = view.renderer.getContents()[0];
      const walker = doc.createTreeWalker(doc.body, NodeFilter.SHOW_TEXT);
      let node;
      while ((node = walker.nextNode()) && !node.data.includes('The opening line.')) {}
      const at = node.data.indexOf('The opening line.');
      const range = doc.createRange();
      range.setStart(node, at);
      range.setEnd(node, at + 17);
      const { requestJson } = await import('/src/api/client.ts');
      await requestJson('/api/books/' + encodeURIComponent(key) + '/notes', {
        method: 'POST',
        body: JSON.stringify({
          type: 'thought:v1:user:visible',
          content: range.toString(),
          cfi: view.getCFI(index, range),
          chapter: 'Chapter 1',
          color: '66CCFF',
          readerNote: 'Body post',
        }),
      });
    }, book.bookKey);
    await page.reload();
    await page.waitForFunction(
      () =>
        window.chapterRows?.length && document.querySelector('iframe')?.contentWindow.countsVisible === false,
    );
    const markers = () =>
      page.evaluate(
        () =>
          document
            .querySelector('iframe')
            .contentWindow.reader.view.shadowRoot.querySelectorAll('#anx-thoughts button').length,
      );
    assert.equal(await markers(), 0);
    const location = () =>
      page.evaluate(() => document.querySelector('iframe').contentWindow.reader.view.lastLocation.cfi);
    const start = await location();
    const item = await page.evaluate(() => window.chapterRows[0]);
    const chapter = label(item.label.trim() + '的想法').first();
    await page.getByTitle('目录与书签').click();
    await chapter.click();
    await page.getByTestId('thought-input').fill('Chapter note');
    const saved = page.waitForResponse((r) => r.request().method() === 'POST' && r.url().includes('/notes'));
    await label('发送想法').click();
    const receipt = await saved;
    assert.equal(receipt.status(), 201);
    const cfi = receipt.request().postDataJSON().cfi;
    await writeFile(resolve(process.env.ANX_TEMP_DIR, 'chapter.json'), JSON.stringify({ cfi, item }));
    await label('关闭想法面板').click();
    await page.getByTitle('目录与书签').click();
    await chapter.waitFor();
    assert.equal(await chapter.innerText(), '');
    await label('关闭目录与书签').click();
    await page.getByTitle('笔记与想法').click();
    const toggle = label('显示想法数');
    assert(!(await toggle.isChecked()));
    await change(() => toggle.click());
    await page.waitForFunction(() => document.querySelector('iframe')?.contentWindow.countsVisible === true);
    await page.waitForFunction(() =>
      document
        .querySelector('iframe')
        .contentWindow.reader.view.shadowRoot.querySelector('#anx-thoughts button'),
    );
    const visible = await markers();
    await change(() => toggle.click());
    await page.waitForFunction(
      () =>
        !document
          .querySelector('iframe')
          .contentWindow.reader.view.shadowRoot.querySelector('#anx-thoughts button'),
    );
    await change(() => toggle.click());
    await page.waitForFunction(() =>
      document
        .querySelector('iframe')
        .contentWindow.reader.view.shadowRoot.querySelector('#anx-thoughts button'),
    );
    assert.equal(await markers(), visible);
    console.log('PASS rendered EPUB markers off/on/off/on', visible);
    await label('关闭本书笔记').click();
    await page.getByTitle('目录与书签').click();
    await chapter.getByText('1', { exact: true }).waitFor();
    await chapter.click();
    await page.getByText('Chapter note', { exact: true }).first().waitFor();
    assert.equal(await location(), start);
    assert.deepEqual(errors, []);
    console.log(
      'PASS EPUB marker visibility, chapter post and badge, reopen original thread without navigation',
    );
  }
} catch (e) {
  console.error((await page?.locator('body').innerText())?.slice(0, 1150));
  throw e;
} finally {
  await browser?.close();
  await dev.close();
}

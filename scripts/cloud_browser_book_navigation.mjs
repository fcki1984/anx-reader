// Local, disposable Chromium profiles and synthetic books. Block all non-loopback requests.
import assert from 'node:assert/strict';
import { resolve } from 'node:path';
import { setTimeout as delay } from 'node:timers/promises';
import { createServer } from '../web_client/node_modules/vite/dist/node/index.js';
import { epub } from './cloud_browser_epub_fixture.mjs';
import { makePdf } from './cloud_browser_pdf_fixture.mjs';
import { createMockState } from './cloud_browser_mock_state.mjs';
import { revealReaderToolbar } from './cloud_browser_reader_tools.mjs';
import { pdfTool } from './cloud_browser_pdf_tools.mjs';
const { chromium } = await import(process.env.PLAYWRIGHT || 'playwright-core');

const dev = await createServer({
  root: resolve('web_client'),
  // A keepalive request can outlive page.route on close. Never forward it
  // to the developer's default API proxy.
  server: { host: '127.0.0.1', port: 0, hmr: false, proxy: { '/api': { bypass: () => false } } },
  logLevel: 'error',
});
const errors = [];
let browser, page;
try {
  await dev.listen();
  const origin = 'http://127.0.0.1:' + dev.httpServer.address().port;
  browser = await chromium.launch({ executablePath: process.env.CHROME, args: ['--disable-gpu', '--no-sandbox'] });
  console.log('Chromium', browser.version());
  for (const format of ['epub', 'pdf']) {
    const pdf = format === 'pdf';
    const book = { title: 'Navigation', format, bookKey: format, filePath: 'test.' + format,
      fileSha256: 'edition-' + format, hasFile: true, progressHlc: 'test-hlc',
      lastReadPosition: '', readingPercentage: 0, progressUpdateTimeIso: new Date(0).toISOString() };
    const writes = [];
    let notes = [];
    let partial = true;
    const deletes = [];
    const preferences = {};
    const state = createMockState();
    page = await browser.newPage({ viewport: { width: 1360, height: 800 }, reducedMotion: 'reduce' });
    page.setDefaultTimeout(10000);
    page.on('pageerror', (e) => errors.push(e.message));
    await page.addInitScript(() => { window.EventSource = class extends EventTarget { constructor() { super(); window.sync = this; } close() {} }; });
    await page.route('**/*', (route) => {
      const req = route.request();
      const url = new URL(req.url());
      if (url.origin !== origin) {
        errors.push('Unexpected request outside fixture');
        return route.abort();
      }
      const path = url.pathname;
      if (!path.startsWith('/api/')) return route.continue();
      if (path === '/api/web/state') return state(route);
      if (path.endsWith('.' + format) || (pdf && path === '/api/pdf/pdf/block/0')) return route.fulfill({
        contentType: pdf ? 'application/pdf' : 'application/epub+zip', body: pdf ? makePdf() : epub,
      });
      if (pdf && path === '/api/pdf/pdf/thumbnail/2') return route.fulfill({
        contentType: 'image/svg+xml', body: '<svg xmlns="http://www.w3.org/2000/svg" width="480" height="740"><rect width="480" height="740" fill="#ddd"/></svg>',
      });
      if (pdf && path === '/api/pdf/pdf/corrections') return route.fulfill({ json: {
        id: 'pdf', items: [{ id: 'pdf/2', data: { partial, lines: [
          { text: 'market market', box: [.12, .4, .72, .45] },
          { text: 'manual', box: [0, 0, 0, 0] },
        ] } }],
      } });
      if (path === '/api/auth/me') return route.fulfill({ json: { deviceId: 'clock', libraryId: 'demo', generation: '1' } });
      if (path === '/api/books/' + format) return route.fulfill({ json: book });
      if (req.method() === 'DELETE') {
        deletes.push([path, req.headers()['x-anx-base-seq']]);
        const target = notes.find((n) => '/api/notes/' + encodeURIComponent(n.noteKey) === path);
        if (!target || String(target.serverSeq) !== req.headers()['x-anx-base-seq']) return route.fulfill({ status: 409, json: {} });
        notes = notes.filter((n) => n !== target);
        return route.fulfill({ json: { ok: true, noteKey: target.noteKey, seq: target.serverSeq + 1 } });
      }
      if (path === '/api/books/' + format + '/notes') return route.fulfill({ json: { bookKey: format, notes } });
      if (path === '/api/preferences/values/notes' || path === '/api/preferences/notes') {
        if (req.method() === 'PATCH') Object.assign(preferences, req.postDataJSON());
        return route.fulfill({ json: { values: preferences, conflicts: [] } });
      }
      if (path.endsWith('/progress')) {
        const body = req.postDataJSON();
        writes.push(body.lastReadPosition);
        return route.fulfill({ json: { ...book, ...body } });
      }
      return route.fulfill({ json: { payload: {}, values: {}, conflicts: [], items: [], notes: [], themes: [], groups: [], tags: [], books: [] } });
    });
    const first = () => pdf ? page.locator('[data-pdf-page="1"] canvas').waitFor() :
      page.waitForFunction(() => document.querySelector('iframe')?.contentWindow.reader?.view?.renderer.getContents()[0]?.index === 0);
    const second = () => pdf ? page.locator('[data-pdf-page="2"] canvas').waitFor() :
      page.waitForFunction(() => document.querySelector('iframe').contentWindow.reader.view.renderer.getContents()[0]?.index === 1);
    const title = (name) => page.getByTitle(name, { exact: true });
    const back = title('书内后退'), forward = title('书内前进');
    await page.goto(origin + '/read/' + format);
    await first();
    await delay(500);
    await title(pdf ? '搜索' : '书内搜索').click();
    // Existing reader panels reserve one same-URL entry for dismissal.
    await page.waitForFunction(() => history.state?.anxReaderLayer);
    const length = await page.evaluate(() => history.length);
    const input = pdf ? page.getByLabel('书内关键词') : page.getByPlaceholder('输入原文关键词…');
    await input.fill(pdf ? 'needle' : '0511');
    await input.press('Enter');
    const hits = page.locator('aside button').filter({ hasText: pdf ? 'needle' : '0511' });
    await hits.nth(1).click();
    const dialog = page.getByRole('dialog', { name: '原文预览' });
    await dialog.waitFor();
    assert.equal(await dialog.locator('mark').innerText(), pdf ? 'needle' : '0511');
    await delay(1800);
    await first();
    assert.deepEqual(writes, []);
    await page.keyboard.press('Escape');
    await dialog.waitFor({ state: 'hidden' });
    await first();
    assert.equal(await back.count(), 0);
    await hits.nth(1).click();
    await dialog.getByText('从此处阅读').click();
    await second();
    if (pdf) {
      const focused = page.locator('[data-pdf-match]');
      await focused.waitFor();
      const secondOffset = Number(await focused.getAttribute('data-pdf-match'));
      assert(secondOffset > 20);
      assert(await focused.evaluate((el) => el.getBoundingClientRect().top < innerHeight));
      await hits.first().click();
      await dialog.getByText('从此处阅读').click();
      await page.waitForFunction(() => document.querySelector('[data-pdf-match]')?.dataset.pdfMatch === '6');
      await back.click();
      await page.waitForFunction((offset) => Number(document.querySelector('[data-pdf-match]')?.dataset.pdfMatch) === offset, secondOffset);
      console.log('PASS PDF two distinct same-page offsets, history target', 6, secondOffset);
    }
    await back.click();
    await first();
    await forward.click();
    await second();
    await back.click();
    await first();
    await title(pdf ? '目录' : '目录与书签').click();
    const query = page.getByPlaceholder('筛选章节标题');
    await query.fill('second');
    const toc = page.locator('aside');
    await toc.getByText('Second', { exact: true }).filter({ visible: true }).waitFor();
    assert.equal(await toc.getByText('First', { exact: true }).isVisible(), false);
    await query.fill('');
    await toc.getByText('First', { exact: true }).waitFor();
    await toc.getByText('Second', { exact: true }).click();
    await second();
    await page.locator('[title="书内前进"]:disabled').waitFor();
    await back.click();
    await first();
    if (pdf) {
      await title('https://example.invalid/confirm').click();
      const confirm = page.getByRole('dialog', { name: '打开外部链接？' });
      await confirm.getByRole('link', { name: '在新标签页打开' }).waitFor();
      await page.keyboard.press('Escape');
      await confirm.waitFor({ state: 'hidden' });
      await title('转到 PDF 链接位置').click();
      await second();
      await back.click();
      await first();
      console.log('PASS PDF cancel external link without request, internal link and book back');
      await title('搜索').click();
      await input.fill('market');
      await input.press('Enter');
      // A cropped recognition has no offsets for the full page. Only the
      // complete correction can replace native text and supply search hits.
      await page.locator('aside').getByText(/未找到匹配文字/).waitFor();
      partial = false;
      await page.evaluate(() => window.sync.dispatchEvent(new MessageEvent('sync', {
        data: JSON.stringify({ seq: 5, changes: [{ type: 'pdf.ocr', bookKey: 'pdf' }] }),
      })));
      await page.locator('aside button').filter({ hasText: 'market' }).nth(1).click();
      await dialog.getByText('从此处阅读').click();
      const mark = page.locator('[data-pdf-match]');
      await mark.waitFor();
      const left = await mark.evaluate((node) => parseFloat(node.style.left));
      assert(left > 40 && left < 50);
      await input.fill('manual');
      await input.press('Enter');
      await page.locator('aside button').filter({ hasText: 'manual' }).click();
      await dialog.getByText('从此处阅读').click();
      await page.getByText('未能核对这段文字，请对照原页和选文。').waitFor();
      assert.equal(await mark.count(), 0);
      await back.click();
      await mark.waitFor();
      assert.equal(await mark.evaluate((node) => parseFloat(node.style.left)), left);
      await back.click();
      await first();
      console.log('PASS PDF skipped cropped OCR, refreshed full-page correction, second occurrence, no false rectangle for a manual edit');
    }
    assert.equal(await page.evaluate(() => history.length), length);
    await page.evaluate(() => history.back());
    await page.locator('aside').waitFor({ state: 'hidden' });
    await first();
    assert.equal(new URL(page.url()).pathname, '/read/' + format);
    assert.deepEqual(errors, []);
    console.log('PASS', format, 'preview/cancel without progress, explicit continue, back/forward, filter, branch, browser history');
    // Reload with notes to leave the search/history checks above independent.
    partial = true;
    const note = (noteKey, day, extra = {}) => ({
      noteKey, bookKey: format, color: '#AAbBcc', content: pdf ? 'first' : 'b Line',
      chapter: 'Second', type: 'highlight', serverSeq: 1, hasConflict: false,
      isThought: false, isDeleted: false, updateTimeIso: new Date(day * 86400000).toISOString(),
      cfi: pdf ? 'pdf-sel:v1:p=2&s=0&e=5' : 'epubcfi(/6/4!/4/2,/1:0,/1:6)',
      ...extra,
    });
    notes = [
      note('target', 99),
      note('other', 100, { chapter: 'First', content: pdf ? 'In' : 'a Line', type: 'underline',
        color: 'FFE012', cfi: pdf ? 'pdf-sel:v1:p=1&s=0&e=2' : 'epubcfi(/6/2!/4/2,/1:0,/1:6)' }),
      note('saved', 98, { type: 'bookmark', serverSeq: 37, color: '0.5', content: 'Save me',
        cfi: pdf ? 'epubcfi(/6/4)' : 'epubcfi(/6/4!/4/2/1:0)' }),
      note('keep', 97, { type: 'bookmark', serverSeq: 42, chapter: 'First', color: '0.1', content: 'Keep me',
        cfi: pdf ? 'epubcfi(/6/2)' : 'epubcfi(/6/2!/4/2/1:0)' }),
      ...(pdf ? [note('region', 85, { cfi: 'pdf-rect:v1:p=2&r=0.1,0.2,0.5,0.4', content: 'Region' })] : []),
      note('deleted', 105, { isDeleted: true }),
      ...Array.from({ length: 68 }, (_, i) => note('memo' + i, i, {
        cfi: 'ai-note:' + (i + 1), type: 'thought', isThought: true,
        chapter: '', content: '', readerNote: 'Question ' + i,
      })),
    ];
    await page.reload();
    await first();
    await delay(1800);
    const before = writes.length;
    const openNotes = async () => {
      if (pdf) return pdfTool(page, '笔记与批注');
      await revealReaderToolbar(page);
      await title('笔记与想法').click();
    };
    await openNotes();
    const list = page.getByTestId('book-note-list');
    const row = (key) => list.locator('[data-book-note="' + key + '"]');
    const keys = () => list.locator('[data-book-note]').evaluateAll((els) => els.map((el) => el.dataset.bookNote));
    const queryNotes = page.getByLabel('搜索本书笔记');
    const category = page.getByLabel('笔记内容', { exact: true });
    const sort = page.getByLabel('笔记排序');
    const preview = page.getByRole('dialog', { name: '笔记预览' });
    await row('target').waitFor();
    assert.equal((await keys()).length, 60);
    assert.deepEqual((await keys()).slice(0, 3), ['other', 'target', 'saved']);
    await page.getByLabel('含书签').uncheck();
    assert.equal(await row('saved').count(), 0);
    await category.selectOption('bookmarks');
    assert.deepEqual(await keys(), ['saved', 'keep']);
    await row('saved').getByText('Save me').click();
    await preview.waitFor();
    await page.evaluate(() => history.back());
    await preview.waitFor({ state: 'hidden' });
    // EPUB has a second bookmark list in its table of contents.
    if (!pdf) {
      await title('目录与书签').click();
      await page.getByRole('button', { name: '书签 (2)' }).click();
    }
    const remove = page.locator('aside [data-book-note="saved"]').getByTitle('删除书签');
    let question;
    page.once('dialog', async (dialog) => {
      question = dialog.message();
      await dialog.dismiss();
    });
    await remove.click();
    assert.match(question, /Save me/);
    assert.deepEqual(deletes, []);
    page.once('dialog', (dialog) => dialog.accept());
    const deleted = page.waitForResponse((response) => response.request().method() === 'DELETE');
    await remove.click();
    assert.equal((await deleted).status(), 200);
    await remove.waitFor({ state: 'hidden' });
    await page.locator('aside [data-book-note="keep"]').waitFor();
    await first();
    assert.deepEqual(deletes, [['/api/notes/saved', '37']]);
    if (!pdf) await openNotes();
    await row('keep').waitFor();
    assert.deepEqual(await keys(), ['keep']);
    console.log('PASS', format, 'cancel and confirm bookmark delete by note key with base sequence 37, kept the current bookmark and page');
    await category.selectOption('highlights');
    await page.getByLabel('颜色 #AABBCC').click();
    assert.deepEqual(await keys(), ['target']);
    await page.getByText('全部颜色', { exact: true }).click();
    await sort.selectOption('cfi');
    await page.waitForFunction(() => document.querySelector('[data-book-note]')?.dataset.bookNote === 'target');
    assert.deepEqual(await keys(), ['target', 'other']);
    await page.getByRole('button', { name: '降序', exact: true }).click();
    await page.getByRole('button', { name: '升序', exact: true }).waitFor();
    assert.deepEqual(await keys(), ['other', 'target']);
    await sort.selectOption('createdTime');
    await page.waitForFunction(() => document.querySelector('[data-book-note]')?.dataset.bookNote === 'target');
    await page.getByRole('button', { name: '升序', exact: true }).click();
    await page.getByRole('button', { name: '降序', exact: true }).waitFor();
    assert.deepEqual(await keys(), ['other', 'target']);
    await category.selectOption('thoughts');
    await queryNotes.fill('question');
    await list.getByText('加载更多笔记').click();
    assert.equal((await keys()).length, 68);
    await row('memo1').getByText('Question 1', { exact: true }).click();
    await preview.waitFor();
    assert.equal(await preview.getByText('从此处阅读').count(), 0);
    const offset = await list.evaluate((el) => el.scrollTop);
    assert(offset > 500);
    await preview.getByText('查看/编辑想法').click();
    await page.getByLabel('关闭想法面板').click();
    await row('memo1').waitFor();
    assert.equal(await list.evaluate((el) => el.scrollTop), offset);
    await page.getByLabel(pdf ? '关闭 PDF 面板' : '关闭本书笔记').click();
    await list.waitFor({ state: 'hidden' });
    await openNotes();
    await row('memo1').waitFor();
    assert.equal(await queryNotes.inputValue(), 'question');
    assert.equal(await category.inputValue(), 'thoughts');
    assert.equal(await list.evaluate((el) => el.scrollTop), offset);
    await queryNotes.fill('Second');
    await category.selectOption('highlights');
    assert.deepEqual(await keys(), ['target']);
    await row('target').getByText(pdf ? 'first' : 'b Line', { exact: true }).click();
    await preview.waitFor();
    await delay(1800);
    await first();
    assert.equal(writes.length, before, 'opening/filtering/previewing notes changed progress');
    await preview.getByText('从此处阅读').click();
    await second();
    await back.click();
    await first();
    assert.deepEqual(errors, []);
    console.log('PASS', format, 'book notes: query, color, bookmarks, time and position, 68 thoughts, scroll', offset,
      'restored after thread and reopen, preview no progress, explicit jump and book back');
    // Phone-sized drawers shield the page. Return, then explicitly continue.
    await page.getByLabel(pdf ? '关闭 PDF 面板' : '关闭本书笔记').click();
    await list.waitFor({ state: 'hidden' });
    await page.setViewportSize({ width: 390, height: 844 });
    await delay(1800);
    const phoneBefore = writes.length;
    await openNotes();
    await list.waitFor();
    assert.equal(await queryNotes.inputValue(), 'Second');
    assert(await list.evaluate((el) => !!el.closest('[data-reader-overlay="drawer"]') && el.clientHeight > 120 && el.scrollWidth <= el.clientWidth));
    if (pdf) {
      await category.selectOption('regions');
      assert.deepEqual(await keys(), ['region']);
      await page.waitForFunction(() => document.querySelector('aside img[alt*="框选区域"]')?.naturalWidth > 0);
      await category.selectOption('highlights');
    }
    await row('target').getByText(pdf ? 'first' : 'b Line', { exact: true }).click();
    await preview.waitFor();
    await first();
    await delay(1800);
    assert.equal(writes.length, phoneBefore);
    await preview.getByText('从此处阅读').click();
    await list.waitFor({ state: 'hidden' });
    await second();
    for (let i = 0; i < 50 && writes.length === phoneBefore; i++) await delay(100);
    assert(writes.length > phoneBefore, 'an explicit jump must save the new position');
    assert.match(writes.at(-1), /^epubcfi\(\/6\/4(?:\D|$)/);
    assert.deepEqual(deletes, [['/api/notes/saved', '37']]);
    assert.deepEqual(errors, []);
    console.log('PASS', format, '390px drawer restored filters, preview kept position, explicit jump closed drawer and saved the second section');
    await page.close();
  }
} catch (e) {
  console.error(errors);
  if (page && !page.isClosed()) console.error((await page.locator('body').innerText()).slice(0, 900));
  throw e;
} finally {
  await browser?.close();
  await dev.close();
}

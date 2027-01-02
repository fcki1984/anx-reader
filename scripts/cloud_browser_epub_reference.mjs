// Two synthetic book records, intercepted HTTP only, fresh storage at each size.
import assert from 'node:assert/strict';
import { revealReaderToolbar } from './cloud_browser_reader_tools.mjs';
import { mkdir, mkdtemp, readFile, rm } from 'node:fs/promises';
import { tmpdir } from 'node:os';
import { execFileSync } from 'node:child_process';
import { resolve } from 'node:path';
import { setTimeout as delay } from 'node:timers/promises';
import { createServer } from '../web_client/node_modules/vite/dist/node/index.js';
import { epub, makeEpub } from './cloud_browser_epub_fixture.mjs';
import { createMockState } from './cloud_browser_mock_state.mjs';
const playwright = await import(process.env.PLAYWRIGHT || 'playwright-core');
const engine = process.env.ENGINE === 'webkit' ? 'webkit' : 'chromium';
const driver = (playwright.default ?? playwright)[engine];
const evidence = process.env.EVIDENCE;
const translation = makeEpub('Wave');
const wideTaps = process.env.EPUB_TAPS === 'wide';
const taps = process.env.EPUB_TAPS ? await import('./cloud_browser_epub_taps.mjs') : null;
const ruleCheck = process.env.REFERENCE_RULES ? await import('./cloud_browser_epub_rule_refresh.mjs') : null;
const columnCheck = process.env.EPUB_COLUMNS ? await import('./cloud_browser_epub_columns.mjs') : null;
const columnBaselineCheck = process.env.EPUB_COLUMNS_BASELINE ? await import('./cloud_browser_epub_columns.mjs') : null;
const columnRecoveryCheck = process.env.EPUB_COLUMNS_RECOVERY ? await import('./cloud_browser_epub_columns.mjs') : null;
const comics = process.env.REFERENCE_COMIC ? await import('./cloud_browser_parallel_comic.mjs') : null;
let pdf;
if (comics || process.env.THOUGHT_PANES || process.env.READER_ACTIONS || process.env.READER_PREFS || process.env.REFERENCE_PDF) {
  const temp = await mkdtemp(resolve(tmpdir(), 'anx-actions-'));
  try {
    const file = resolve(temp, 'cited.pdf');
    execFileSync('dart', ['server/test/pdf_fixture.dart', file, ...(comics || process.env.REFERENCE_PDF ? ['9'] : [])]);
    pdf = await readFile(file);
  } finally {
    await rm(temp, { recursive: true, force: true });
  }
}
if (evidence) await mkdir(evidence, { recursive: true });
const dev = await createServer({
  root: resolve(process.env.REFERENCE_WEB_ROOT || 'web_client'),
  ...(process.env.REFERENCE_CACHE ? { cacheDir: process.env.REFERENCE_CACHE } : {}),
  // Late reading-time keepalives can outlive page.route on navigation.
  // Never send this synthetic session to the developer's API proxy.
  server: {
    host: '127.0.0.1', port: Number(process.env.REFERENCE_PORT || 0), hmr: false,
    proxy: { '/api': { bypass: () => false } },
  },
  logLevel: 'error',
});
let browser;
try {
  await dev.listen();
  const origin = 'http://127.0.0.1:' + dev.httpServer.address().port;
  browser = await driver.launch({
    executablePath: process.env.CHROME,
    args: engine === 'webkit' ? [] : ['--disable-gpu', '--no-sandbox'],
  });
  console.log(engine, browser.version());
  for (const [width, height] of columnRecoveryCheck
    ? [[1920, 1000]]
    : columnBaselineCheck
    ? [[3840, 1200]]
    : columnCheck
      ? [[1920, 1000], [3840, 1200], [390, 844]]
    : wideTaps ? [[1920, 940], [3840, 1060]]
    : [[1280, 800], ...(taps ? [[960, 720]] : []), [390, 844]]) {
    const books = ['main', 'other'].map((bookKey, i) => ({
      title: i ? '对照译本' : '海上见闻',
      author: i ? '另一位作者' : '作者',
      bookKey,
      format: 'epub',
      fileSha256: bookKey + '-edition',
      filePath: bookKey + '.epub',
      hasFile: true,
      lastReadPosition: '',
      readingPercentage: 0,
      progressUpdateTimeIso: new Date(0).toISOString(),
      progressHlc: 'initial-' + bookKey,
    }));
    if (pdf) books.push({ ...books[0], bookKey: 'pdf', format: 'pdf', title: '引文图册',
      filePath: 'cited.pdf', fileSha256: 'test-pdf' });
    if (process.env.REFERENCE_PDF) {
      books.push({ ...books[2], bookKey: 'secondPdf', title: '第二图册', filePath: 'second.pdf',
        fileSha256: 'second-pdf', lastReadPosition: 'epubcfi(/6/8)', readingPercentage: 4 / 9 });
      books.push({ ...books[0], bookKey: 'markdown', title: '文字笔记', format: 'md',
        filePath: 'source.md', fileSha256: 'text-edition' });
    }
    const comicRoute = comics?.fixtures(books);
    const mockState = createMockState();
    const notes = [];
    const opened = [];
    const testPrefs = process.env.READER_PREFS ? await import('./cloud_browser_reading_prefs.mjs') : null;
    const values = testPrefs?.nativeSettings() ?? taps?.settings(width) ?? {};
    const patches = [];
    let seq = 0;
    const writes = [],
      errors = [];
    const page = await browser.newPage({
      viewport: { width, height },
      reducedMotion: testPrefs ? 'no-preference' : 'reduce',
      hasTouch: !!taps && width === 390,
    });
    page.setDefaultTimeout(12000);
    page.on('pageerror', (e) => {
      errors.push(e.message);
      console.error(e.stack || e.message);
    });
    await page.addInitScript(() => {
      window.EventSource = class extends EventTarget {
        close() {}
      };
    });
    const routeHandler = (route) => {
      const req = route.request(),
        url = new URL(req.url()),
        path = url.pathname;
      if (url.origin !== origin) return route.abort();
      if (!path.startsWith('/api/')) return route.continue();
      const comic = comicRoute?.(req, path);
      if (comic) return route.fulfill(comic);
      if (path === '/api/ai/turns') return route.fulfill({ json: { turns: [] } });
      if (path === '/api/web/state') return mockState(route);
      if (path.endsWith('.md')) return route.fulfill({ contentType: 'text/plain; charset=utf-8',
        body: '# <b>原文</b>\n\n' + '第一段 MARKDOWN 字符。\n\n'.repeat(200) });
      if (path.endsWith('.pdf')) return route.fulfill({ contentType: 'application/pdf', body: pdf });
      if (path.endsWith('.epub')) {
        assert.equal(url.searchParams.get('libraryId'), 'demo');
        assert.equal(url.searchParams.get('generation'), '1');
        return route.fulfill({
          contentType: 'application/epub+zip',
          body: path.endsWith('/other.epub') ? translation : ruleCheck?.pairedBook ?? taps?.book ?? epub,
        });
      }
      if (path === '/api/auth/me')
        return route.fulfill({ json: { deviceId: 'ref', libraryId: 'demo', generation: '1' } });
      if (testPrefs && path === '/api/preferences/values/appearance')
        return route.fulfill({ json: { values: {themeColor:0xffc66195}, conflicts:[] } });
      if (path === '/api/preferences/values/reading' || path === '/api/preferences/reading') {
        if (req.method() === 'PATCH') {
          patches.push(req.postDataJSON());
          Object.assign(values, patches.at(-1));
        }
        return route.fulfill({ json: { values, conflicts: [] } });
      }
      if (path === '/api/books') return route.fulfill({ json: { books } });
      if (path === '/api/notes') return route.fulfill({ json: { notes } });
      if (path.startsWith('/api/notes/')) {
        const removeMark = path.endsWith('/remove-mark');
        const key = path.split('/').at(removeMark ? -2 : -1);
        const n = notes.find((n) => n.noteKey === key);
        assert(n);
        if (removeMark || req.method() === 'DELETE') {
          if (removeMark) {
            assert.equal(req.method(), 'POST');
            assert(!n.readerNote);
            assert.equal(req.headers()['x-anx-base-seq'], String(n.serverSeq));
          }
          notes.splice(notes.indexOf(n), 1);
          return route.fulfill({ json: { ok: true, noteKey: key, seq: ++seq } });
        }
        Object.assign(n, req.postDataJSON());
        n.serverSeq = ++seq;
        return route.fulfill({ json: n });
      }
      for (const book of books) {
        const base = '/api/books/' + book.bookKey;
        if (path === base) return route.fulfill({ json: book });
        if (path === base + '/opened') {
          opened.push(book.bookKey);
          return route.fulfill({ json: { lastReadAtIso: req.postDataJSON().readAt } });
        }
        if (path === base + '/reading-time') {
          book.totalReadingSeconds = (book.totalReadingSeconds || 0) + req.postDataJSON().deltaSeconds;
          return route.fulfill({ json: { ok: true, seq: ++seq, totalReadingSeconds: book.totalReadingSeconds } });
        }
        if (path === base + '/notes') {
          if (req.method() === 'GET')
            return route.fulfill({ json: { notes: notes.filter((n) => n.bookKey === book.bookKey) } });
          const data = req.postDataJSON();
          const isThought = data.type === 'thought';
          const note = {
            ...data,
            bookKey: book.bookKey,
            serverSeq: ++seq,
            noteKey: 'note-' + seq,
            createTimeIso: new Date().toISOString(),
            isThought,
            thoughtId: data.clientThoughtId,
          };
          notes.push(note);
          return route.fulfill({ json: note });
        }
        if (path === base + '/progress') {
          const data = req.postDataJSON();
          writes.push({ book: book.bookKey, ...data });
          console.log(width, writes.at(-1));
          Object.assign(book, data, { progressUpdateTimeIso: data.readAt, progressHlc: 'test-hlc' });
          return route.fulfill({ json: book });
        }
      }
      // Local lookup by edition only. Other AI and translation requests are unexpected.
      if (path === '/api/ai/passage-discussions' && req.method() === 'GET') {
        const params = url.searchParams;
        const source = books.find(b => b.bookKey === params.get('bookKey'));
        if (!source || source.fileSha256 !== params.get('fileSha256') ||
            [...params.keys()].some(k => !['bookKey', 'fileSha256', 'page'].includes(k)))
          errors.push('Invalid local discussion lookup');
        return route.fulfill({ json: { questions: [] } });
      }
      if (path.startsWith('/api/ai/') || path.startsWith('/api/translate/')) errors.push(path);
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
    };
    await page.route('**/*', routeHandler);
    const makeFreshPage = async () => {
      const fresh = await browser.newPage({
        viewport: { width, height },
        reducedMotion: 'reduce',
      });
      fresh.setDefaultTimeout(12000);
      fresh.on('pageerror', (e) => {
        errors.push(e.message);
        console.error(e.stack || e.message);
      });
      await fresh.addInitScript(() => {
        window.EventSource = class extends EventTarget { close() {} };
      });
      await fresh.route('**/*', routeHandler);
      return fresh;
    };
    const shot = async (name) => {
      if (evidence) await page.screenshot({ path: resolve(evidence, width + '-' + name + '.png') });
    };
    const click = async (title) => {
      const item = page.getByTitle(title, { exact: true });
      if (!await item.isVisible() && !await page.locator('dialog[open]').count())
        await revealReaderToolbar(page, /参考|并排阅读$/.test(title) && title !== '并排阅读' ? 1 : 0);
      await item.click();
    };
    const cfi = (i) =>
      page
        .locator('iframe')
        .nth(i)
        .evaluate((f) => f.contentWindow.reader.view.lastLocation.cfi);
    const visible = (i, target) =>
      page
        .locator('iframe')
        .nth(i)
        .evaluate(async (f, target) => (await f.contentWindow.__anxBookmark([target])) === target, target);
    const ready = async (i) => {
      await page.waitForFunction(
        (i) => document.querySelectorAll('iframe')[i]?.contentWindow.reader?.view?.lastLocation?.cfi,
        i,
      );
      await delay(450);
    };
    const turn = async (i) => {
      const before = await cfi(i);
      await click(i ? '参考下一页' : '下一页 (→)');
      await page.waitForFunction(
        ([i, before]) =>
          document.querySelectorAll('iframe')[i].contentWindow.reader.view.lastLocation.cfi !== before,
        [i, before],
      );
      return cfi(i);
    };
    const choose = async (other) => {
      await click('并排阅读');
      const picker = page.getByRole('dialog', { name: '并排阅读' });
      const pane = page.getByRole('region', { name: '参考阅读' });
      await picker.or(pane).first().waitFor();
      if (await pane.isVisible()) {
        await ready(1);
        await click('更换参考书');
      }
      if (other) await page.getByPlaceholder('按书名或作者查找电子书、PDF 或漫画').fill('另一位');
      await picker.getByRole('button', { name: other ? /对照译本/ : /对照本书/ }).click();
      await ready(1);
    };
    const chapter = async () => {
      await revealReaderToolbar(page, 1);
      await click('参考目录');
      await page.getByRole('dialog').getByText('Second').click();
      await page.waitForFunction(() =>
        document
          .querySelectorAll('iframe')[1]
          .contentWindow.reader.view.lastLocation.cfi.startsWith('epubcfi(/6/4'),
      );
      await delay(250);
    };
    try {
      await page.goto(origin + '/read/main');
      await ready(0);
      if (process.env.THOUGHT_PANES) {
        const { checkThoughtPanes } = await import('./cloud_browser_flat_thoughts.mjs');
        await checkThoughtPanes({ page, ready, choose, click, shot, notes, writes, origin, cfi });
        assert.deepEqual(errors, []);
        console.log(width, 'PASS EPUB and PDF reference thoughts and direct book-note search');
        continue;
      }
      if (comics) {
        await comics.check({ page, ready, click, shot, writes, opened, books, origin, width, cfi, makeFreshPage });
        assert.deepEqual(errors, []);
        console.log(width, 'PASS parallel comics');
        continue;
      }
      if (taps) {
        await taps.check({ page, choose, click, shot, notes, writes, width, cfi });
        assert.deepEqual(errors, []);
        console.log(width, 'PASS');
        continue;
      }
      if (columnCheck) {
        await columnCheck.checkColumns({ page, ready, click, shot, cfi, width, values, patches });
        assert.deepEqual(errors, []);
        console.log(width, 'PASS parallel columns');
        continue;
      }
      if (columnBaselineCheck) {
        await columnBaselineCheck.checkLegacyColumns({ page, ready, click, shot, width });
        assert.deepEqual(errors, []);
        console.log(width, 'PASS legacy four-column reproduction');
        continue;
      }
      if (columnRecoveryCheck) {
        await columnRecoveryCheck.checkFreshBrowserRecovery({ page, ready, click, shot, cfi, makeFreshPage, width, values, patches, books });
        assert.deepEqual(errors, []);
        console.log(width, 'PASS fresh browser recovery');
        continue;
      }
      if (ruleCheck) {
        console.log(width, 'isolated Vite', origin);
        await ruleCheck.checkRuleRefresh({ page, ready, choose, click, shot, writes, width, cfi, turn, visible });
        assert.deepEqual(opened, ['main'], 'Rule reloads and references must not start additional visits');
        assert.deepEqual(errors, []);
        console.log(width, 'PASS');
        continue;
      }
      if (process.env.REFERENCE_CLOCK) {
        await checkClock({ page, choose, cfi, writes, books, width });
        await page.evaluate(() => window.dispatchEvent(new Event('pageshow')));
        const position = await turn(0);
        await delay(220);
        const before = books[0].totalReadingSeconds;
        await page.evaluate(() => {
          window.elapsed += 4000;
          window.dispatchEvent(new Event('offline'));
        });
        await page.getByText(/阅读计时已暂停/).waitFor();
        await shot('clock-paused');
        assert.equal(books[0].totalReadingSeconds, before);
        assert.equal(writes.length, 0);
        await page.evaluate(() => {
          window.elapsed += 240000;
          window.dispatchEvent(new Event('online'));
        });
        await page.getByText('断线前的阅读记录已同步。').waitFor();
        await ready(0);
        await shot('clock-recovered');
        assert.equal(books[0].totalReadingSeconds, before + 4);
        assert.equal(books[1].totalReadingSeconds ?? 0, 0);
        assert.equal(writes.length, 1);
        assert.equal(writes[0].baseProgressHlc, 'initial-main');
        assert.equal(writes[0].lastReadPosition, position);
        console.log(width, 'PASS four-second tail, last turn, no charge for four minutes disconnected');
        const nextPosition = await turn(0);
        await delay(220);
        await page.evaluate(() => window.dispatchEvent(new Event('offline')));
        await page.getByText(/阅读计时已暂停/).waitFor();
        books[0].progressHlc = 'another-device';
        await page.evaluate(() => window.dispatchEvent(new Event('online')));
        await page.getByText(/断线期间云端位置有变化/).waitFor();
        await ready(0);
        await revealReaderToolbar(page);
        await page.getByRole('button', { name: /查看同步详情/ }).click();
        const local = page.getByRole('button', { name: /使用断线前的位置/ });
        await local.waitFor();
        await shot('clock-conflict');
        assert.equal(writes.length, 1, 'no overwrite before a decision');
        await local.click();
        await local.waitFor({ state: 'hidden' });
        assert.equal(writes.length, 2);
        assert.equal(writes[1].resolveProgressHlc, 'another-device');
        assert.equal(writes[1].lastReadPosition, nextPosition);
        console.log(width, 'PASS independent progress offered, written only after explicit choice');
        assert.deepEqual(errors, []);
        continue;
      }
      if (process.env.SELECTION_MENU) {
        const { checkSelection } = await import('./cloud_browser_selection_menu.mjs');
        await checkSelection({ page, ready, choose, click, shot, notes, writes, patches, width });
        assert.deepEqual(errors, []);
        console.log(width, 'PASS');
        continue;
      }
      if (testPrefs) {
        await testPrefs.check({ page, click, ready, choose, cfi, shot, notes, writes, patches, values, origin, width });
        assert.deepEqual(errors, []);
        console.log(width, 'PASS');
        continue;
      }
      if (process.env.REFERENCE_PDF) {
        const { checkParallelPdf } = await import('./cloud_browser_parallel_pdf.mjs');
        await checkParallelPdf({ page, ready, click, shot, notes, writes, opened, books, origin, width, cfi, makeFreshPage });
        assert.deepEqual(errors, []);
        console.log(width, 'PASS parallel PDF');
        continue;
      }
      if (pdf) {
        const { testReaderActions } = await import('./cloud_browser_reader_actions.mjs');
        await testReaderActions({ page, click, ready, shot, notes, writes, books, origin });
        assert.deepEqual(errors, []);
        console.log(width, 'PASS');
        continue;
      }
      await testReferences({ page, choose, click, ready, chapter, shot, notes, writes, books });
      await page.goto(origin + '/read/main');
      await ready(0);
      const original = await turn(0);
      await delay(1750);
      assert.equal(books[0].lastReadPosition, original);
      await choose(false);
      assert(await visible(1, original), 'same book opens on original');
      const frames = await page.locator('iframe').evaluateAll((nodes) =>
        nodes.map((n) => {
          const params = new URL(n.src).searchParams;
          return {
            token: params.get('frameToken'),
            script: JSON.parse(params.get('style')).allowScript,
            sandbox: n.contentWindow.reader.view.renderer
              .getContents()[0]
              .doc.defaultView.frameElement.getAttribute('sandbox'),
            width: n.clientWidth,
            height: n.clientHeight,
          };
        }),
      );
      console.log(
        width,
        'frame dimensions',
        frames.map(({ width, height }) => [width, height]),
      );
      assert.notEqual(frames[0].token, frames[1].token);
      for (const frame of frames) {
        assert.equal(frame.script, false);
        assert.equal(frame.sandbox, 'allow-same-origin');
        assert(frame.width >= 300 && frame.height >= 240);
      }
      const mainBefore = await cfi(0);
      await chapter();
      const at = await turn(1);
      await shot('same');
      assert.equal(await cfi(0), mainBefore);
      if (width === 390) {
        await page.setViewportSize({ width: 760, height: 390 });
        await delay(550);
        await shot('landscape');
        assert.equal(
          await page
            .locator('iframe')
            .first()
            .evaluate((f) => f.clientWidth),
          380,
        );
        assert(await visible(1, at), 'rotation keeps the reference anchor visible');
        await page.setViewportSize({ width, height });
        await delay(550);
        assert(await visible(1, at));
      }
      await click('结束并排阅读');
      await delay(1800);
      assert(await visible(0, original), 'close returns to original');
      assert.equal(writes.length, 1);
      await choose(false);
      assert(await visible(1, at), 'reopens reference at last turn');
      const refBefore = await cfi(1);
      await page.locator('iframe').nth(1).evaluate((frame) => {
        const win = frame.contentWindow;
        const { range } = win.reader.view.lastLocation;
        const doc = range.startContainer.ownerDocument;
        const selected = range.cloneRange();
        selected.setEnd(selected.startContainer, selected.startOffset + 4);
        doc.getSelection().removeAllRanges();
        doc.getSelection().addRange(selected);
        doc.dispatchEvent(new win.PointerEvent('pointerup', { bubbles: true }));
      });
      const refMenu = page.getByRole('group', { name: '参考选文操作', exact: true });
      await refMenu.waitFor();
      const primary = await page.locator('iframe').first().boundingBox();
      await page.mouse.move(primary.x + primary.width / 2, primary.y + primary.height / 2);
      await page.mouse.wheel(0, 100);
      await page.waitForFunction(before => document.querySelector('iframe').contentWindow.reader.view.lastLocation.cfi !== before, original);
      const newMain = await cfi(0);
      assert(await refMenu.isVisible(), 'scrolling the main book leaves the reference selectable');
      await page.keyboard.press('Escape');
      await refMenu.waitFor({ state: 'hidden' });
      await delay(1750);
      assert.equal(books[0].lastReadPosition, newMain);
      assert.equal(await cfi(1), refBefore);
      const promoted = page.waitForResponse((response) =>
        new URL(response.url()).pathname === '/api/books/main/progress' &&
        response.request().postDataJSON().lastReadPosition === refBefore,
      );
      await revealReaderToolbar(page, 1);
      await page.getByText('从这里继续读').click();
      await Promise.all([delay(2000), promoted]);
      assert.equal(await page.locator('iframe').count(), 1);
      assert(await visible(0, refBefore), 'same-book promote visible');
      assert.equal(books[0].lastReadPosition, refBefore);
      await choose(true);
      const texts = await page
        .locator('iframe')
        .evaluateAll((nodes) =>
          nodes.map((n) =>
            n.contentWindow.reader.view.renderer.getContents()[0].doc.body.innerText.slice(0, 40),
          ),
        );
      assert(texts[0].includes('Line') && texts[1].includes('Wave'));
      const priorSearch = await cfi(1);
      await click('搜索参考书');
      await page.getByPlaceholder('在参考书中查找原文').fill('Wave 0042');
      await page.getByRole('button', { name: '查找', exact: true }).click();
      await page.getByRole('dialog').locator('mark').first().click();
      await delay(400);
      assert.notEqual(await cfi(1), priorSearch);
      await chapter();
      const other = await turn(1);
      await shot('other');
      await delay(1750);
      assert.equal(books[1].lastReadPosition, '');
      assert.equal(writes.length, 3);
      await click('目录与书签');
      await page.locator('aside').getByText('First', { exact: true }).click();
      await page.locator('aside').waitFor({ state: 'hidden' });
      await delay(1800);
      assert.equal(await cfi(1), other);
      const mainAfterToc = books[0].lastReadPosition;
      assert(mainAfterToc.includes('/6/2!'));
      books[1].fileSha256 = 'revised';
      await revealReaderToolbar(page, 1);
      await page.getByText('从这里继续读').click();
      await page.getByText(/参考书已删除/).waitFor();
      assert.equal(await page.locator('iframe').count(), 2);
      assert.equal(writes.length, 4);
      books[1].fileSha256 = 'other-edition';
      await revealReaderToolbar(page, 1);
      await page.getByText('从这里继续读').click();
      await page.waitForURL(/\/read\/other\?/);
      await ready(0);
      // The first location can be provisional, prior to Foliate resolving
      // the requested CFI and delivering onLoadEnd after layout.
      await page.getByText('正在排版打开书籍…', { exact: true }).waitFor({ state: 'hidden' });
      await delay(1900);
      assert(await visible(0, other), 'other book promote visible');
      assert.equal(books[1].lastReadPosition, other);
      assert.equal(books[0].lastReadPosition, mainAfterToc);
      assert.equal(writes.length, 5);
      assert.deepEqual(errors, []);
      console.log(width, 'PASS');
    } catch (error) {
      console.error(error);
      await shot('failure').catch(() => {});
      console.error(await page.locator('body').innerText().catch(() => 'No page available'));
      throw error;
    } finally {
      await page.close();
    }
  }
} finally {
  await browser?.close();
  await dev.close();
}

async function testReferences({ page, choose, click, ready, chapter, shot, notes, writes, books }) {
  const button = (name) => page.getByRole('button', { name, exact: true });
  async function select(index, offset = 2) {
    await page
      .locator('iframe')
      .nth(index)
      .evaluate((frame, offset) => {
        const w = frame.contentWindow,
          d = w.reader.view.renderer.getContents()[0].doc;
        const t = d.querySelector('p').firstChild;
        const range = d.createRange();
        range.setStart(t, offset);
        range.setEnd(t, offset + 4);
        const sel = d.getSelection();
        sel.removeAllRanges();
        sel.addRange(range);
        d.dispatchEvent(new w.PointerEvent('pointerup', { bubbles: true }));
      }, offset);
  }
  async function clickMark(index) {
    // A pending note is replaced by its receipt. Wait for the painted layer to
    // resolve back to that receipt before exercising the real click handler.
    await page.waitForFunction((index) => {
      const w = document.querySelectorAll('iframe')[index].contentWindow;
      const { reader } = w;
      const mark = Array.from(reader.annotations.values()).flat()[0];
      if (!mark || mark.id.startsWith('pending:')) return false;
      const { doc, overlayer } = reader.view.renderer.getContents()[0];
      const rect = reader.view.resolveCFI(mark.value).anchor(doc).getClientRects()[0];
      if (!rect) return false;
      const x = rect.left + 3, y = rect.top + rect.height / 2;
      const [hit] = overlayer.hitTest({ x, y });
      if (reader.annotationsByValue.get(hit)?.id !== mark.id) return false;
      doc.dispatchEvent(new w.MouseEvent('click', { bubbles: true, clientX: x, clientY: y }));
      return true;
    }, index);
  }
  const mirrored = async (type, color) => {
    await page.waitForFunction(
      ([type, color]) => {
        const frames = [...document.querySelectorAll('iframe')];
        return (
          frames.length === 2 &&
          frames.every((f) => {
            const reader = f.contentWindow.reader;
            const marks = [...reader.annotations.values()].flat();
            const layer = reader.view.renderer.getContents()[0].overlayer;
            return type
              ? marks.length === 1 &&
                  marks[0].type === type &&
                  marks[0].color.toUpperCase() === color &&
                  layer.element.childElementCount > 0
              : !marks.length && !layer.element.childElementCount;
          })
        );
      },
      [type, color],
    );
  };
  await choose(false);
  const referenceMenu = page.getByRole('group', { name: '参考选文操作', exact: true });
  const primaryMenu = page.getByRole('group', { name: '选文操作', exact: true });
  const panes = page.locator('iframe');
  const locations = () => panes.evaluateAll((nodes) => nodes.map((frame) => frame.contentWindow.reader.view.lastLocation.cfi));
  const initial = await locations();
  for (const i of [1, 0]) {
    await select(1);
    await referenceMenu.waitFor();
    assert.equal(await page.locator('dialog[open]').count(), 0);
    const menu = await referenceMenu.boundingBox();
    const ref = await panes.nth(1).boundingBox();
    assert(menu.x >= ref.x && menu.x + menu.width <= ref.x + ref.width);
    assert(menu.y >= ref.y && menu.y + menu.height <= ref.y + ref.height);
    const frame = await panes.nth(i).boundingBox();
    await page.mouse.click(frame.x + frame.width - 3, frame.y + frame.height / 2);
    await referenceMenu.waitFor({ state: 'hidden' });
    await delay(350);
    assert.deepEqual(await locations(), initial, 'the first margin click only dismisses the selection');
  }
  await select(1);
  await referenceMenu.waitFor();
  await shot('reference-selection');
  await select(0);
  await primaryMenu.waitFor();
  assert.equal(await referenceMenu.count(), 0);
  console.log('PASS non-modal selection, both margins and switching panes');
  await button('更多').click();
  await button('标记样式').click();
  await click('高亮 · 晴空蓝');
  await mirrored('highlight', '#66CCFF');
  await shot('mirror');
  await clickMark(1);
  await click('参考高亮 · 暖阳黄');
  await mirrored('highlight', '#FFEB3B');
  await clickMark(1);
  await button('移除标注').click();
  await mirrored();
  await select(1);
  await button('更多').click();
  await button('标记样式').click();
  await click('切换参考标注方式');
  await click('参考划线 · 嫩芽绿');
  await mirrored('underline', '#81C784');
  await clickMark(0);
  await click('划线改色 · 暖阳黄');
  await mirrored('underline', '#FFEB3B');
  assert.equal(notes.length, 1);
  await button('移除划线').click();
  await mirrored();
  await button('关闭想法面板').click();
  assert.equal(notes.length, 0);
  await chapter();
  await select(1);
  await button('更多').click();
  await button('暂存为出处').click();
  await click('结束并排阅读');
  await choose(true);
  await chapter();
  await select(1);
  await button('更多').click();
  await button('暂存为出处').click();
  await click('结束并排阅读');
  await select(0);
  await button('写想法').click();
  for (const [i, title] of ['海上见闻', '对照译本'].entries()) {
    await button('添加出处').click();
    await page
      .getByRole('dialog')
      .getByRole('button', { name: new RegExp(title) })
      .click();
    await page.getByTestId('thought-input').fill('核对' + i);
    if (!i) {
      await button('关闭想法面板').click();
      await revealReaderToolbar(page);
      await page.getByRole('button', { name: /继续想法草稿/ }).click();
      await page.getByText('出处 · ' + title + ' · Second').waitFor();
    }
    await button('发送想法').click();
    await page.locator('[data-thread-note]').getByText('核对' + i, { exact: true }).waitFor();
    await delay(250);
    const note = notes.find((n) => n.readerNote === '核对' + i);
    assert.equal(JSON.parse(note.referenceJson).bookKey, books[i].bookKey);
  }
  for (const [i, title] of ['海上见闻', '对照译本'].entries()) {
    if (i) {
      await select(0);
      await button('写想法').click();
    }
    await page.getByText('出处 · ' + title + ' · Second').click();
    await shot('preview-' + i);
    if (i) {
      books[i].fileSha256 = 'revised';
      await button('在参考窗打开原书').click();
      await page.getByText(/原件缺失、版本不符/).waitFor();
      assert.equal(await page.locator('iframe').count(), 1);
      books[i].fileSha256 = 'other-edition';
    }
    await button('在参考窗打开原书').click();
    await ready(1);
    await page.getByText('从这里继续读').waitFor();
    await page.waitForFunction(
      () =>
        !document.querySelector('section[aria-label="参考阅读"] button:last-child:disabled') &&
        document
          .querySelectorAll('iframe')[1]
          .contentWindow.reader.view.lastLocation.cfi.startsWith('epubcfi(/6/4'),
    );
    const rendered = await page
      .locator('iframe')
      .nth(1)
      .evaluate((f) => f.contentWindow.reader.view.renderer.getContents()[0].doc.body.innerText.slice(0, 12));
    assert(rendered.includes(i ? 'Wave' : 'Line'));
    assert.equal(await page.getByText(/未能核对这段原文/).count(), 0);
    await shot('source-' + i);
    await click('结束并排阅读');
  }
  // A thought opened in the secondary reader can point back to the primary
  // book. Follow it in the secondary reader, even if it is already mounted.
  await choose(false);
  await click('参考目录');
  await page.getByRole('dialog').getByText('First').click();
  await page.frameLocator('iframe').nth(1).getByRole('button', { name: '想法 2', exact: true }).click();
  await page.getByText('出处 · 海上见闻 · Second').click();
  await button('在参考窗打开原书').click();
  await page.waitForFunction(() =>
    document
      .querySelectorAll('iframe')[1]
      ?.contentWindow.reader?.view?.lastLocation?.cfi.startsWith('epubcfi(/6/4'),
  );
  await ready(1);
  assert(
    (
      await page
        .locator('iframe')
        .first()
        .evaluate((f) => f.contentWindow.reader.view.lastLocation.cfi)
    ).includes('/6/2!'),
  );
  await shot('nested');
  await click('结束并排阅读');
  assert.equal(writes.length, 0, 'annotations and note lookups must not move progress');
  console.log(
    'PASS mark mirroring in both directions, staged references, draft, same/other source preview, version guard',
  );
  await page.evaluate(async () => {
    const { cloudState } = await import('/src/api/cloudState.ts');
    for (const key of cloudState.keys())
      if (key.includes('epub-reference:')) cloudState.removeItem(key);
    await cloudState.flush();
  });
}

// REFERENCE_CLOCK=1 exercises the real Foliate frame and confirmed reading time.
// Advance only the shell's elapsed time. The iframe and timers stay live.
async function checkClock({ page, choose, cfi, writes, books, width }) {
  await choose(true);
  const original = await cfi(0);
  const positions = books.map((b) => b.lastReadPosition);
  const reference = page.locator('iframe').nth(1);
  await reference.evaluate((f) => f.contentWindow.focus());
  await page.evaluate(() => {
    window.dispatchEvent(new Event('pagehide'));
    const wall = Date.now();
    const start = performance.now();
    window.elapsed = 0;
    window.shellInputs = 0;
    for (const name of ['pointerdown', 'keydown', 'wheel'])
      window.addEventListener(name, () => window.shellInputs++);
    Date.now = () => wall + window.elapsed;
    performance.now = () => start + window.elapsed;
    window.dispatchEvent(new Event('pageshow'));
  });
  const charges = [];
  page.on('request', (req) => {
    const path = new URL(req.url()).pathname;
    if (path.endsWith('/reading-time') && req.method() === 'POST')
      charges.push([path.split('/')[3], req.postDataJSON().deltaSeconds]);
  });
  const advance = async (ms) => {
    await page.evaluate(async (ms) => {
      window.elapsed += ms;
      // Let the shell process its one-second checkpoint before the next turn.
      await new Promise((resolve) => setTimeout(resolve, 1100));
    }, ms);
  };
  const turn = async () => {
    const before = await cfi(1);
    await page.keyboard.press('ArrowRight');
    await page.waitForFunction(async (before) => {
      const { cloudState } = await import('/src/api/cloudState.ts');
      const cursor = cloudState.keys().find((key) => key.includes('epub-reference:['));
      const cfi = document.querySelectorAll('iframe')[1].contentWindow.reader.view.lastLocation.cfi;
      return cfi !== before && cloudState.getItem(cursor) === cfi;
    }, before);
  };
  for (let minute = 1; minute <= 4; minute++) {
    await advance(60000);
    await turn();
  }
  const total = () => charges.reduce((sum, [, seconds]) => sum + seconds, 0);
  console.log(width, 'reference turns only, four minutes', charges);
  assert.equal(await page.evaluate(() => window.shellInputs), 0);
  assert.equal(total(), 240);
  await advance(240000);
  assert.equal(total(), 480, 'quiet reading in the focused pane keeps counting');
  await turn();
  await advance(10000);
  await page.evaluate(() => window.dispatchEvent(new Event('pagehide')));
  await delay(300);
  assert.equal(total(), 490, 'the next iframe turn must not restart or duplicate the clock');
  assert(charges.every(([book]) => book === 'main'));
  assert.equal(await cfi(0), original);
  assert.deepEqual(books.map((b) => b.lastReadPosition), positions);
  assert.deepEqual(writes, []);
  console.log(width, 'PASS one clock, four minutes turning and four minutes still, no progress writes', charges);
}

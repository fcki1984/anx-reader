// Disposable Chromium, intercepted API and synthetic books only. Run
// OPENING_CLOCK=1 for the two real reading-time checkpoints as well.
import assert from 'node:assert/strict';
import { execFileSync } from 'node:child_process';
import { createHash } from 'node:crypto';
import { mkdtemp, readFile, rm } from 'node:fs/promises';
import { tmpdir } from 'node:os';
import { resolve } from 'node:path';
import { setTimeout as delay } from 'node:timers/promises';
import { createServer } from '../web_client/node_modules/vite/dist/node/index.js';
import { epub, makeEpub } from './cloud_browser_epub_fixture.mjs';

const playwright = await import(process.env.PLAYWRIGHT || 'playwright-core');
const chromium = (playwright.default ?? playwright).chromium;
const cacheDir = await mkdtemp(resolve(tmpdir(), 'anx-open-fixture-'));
const dev = await createServer({
  root: resolve('web_client'), cacheDir, logLevel: 'error',
  server: { host: '127.0.0.1', port: 0, hmr: false, proxy: { '/api': { bypass: () => false } } },
});
const large = execFileSync('python3', ['-c', [
  'from zipfile import ZipFile',
  'import io, sys',
  'buf=io.BytesIO(sys.stdin.buffer.read())',
  'with ZipFile(buf,"a") as doc: doc.writestr("payload.bin", bytes(11 * 1024**2))',
  'sys.stdout.buffer.write(buf.getvalue())',
].join('\n')], { input: epub, maxBuffer: 16 * 1024 ** 2 });
// A valid container without a readable first chapter reaches the layout
// phase. It must not be reported as a successful visit or a bad download.
const noChapter = execFileSync('python3', ['-c', [
  'from zipfile import ZipFile',
  'import io, sys',
  'buf=io.BytesIO()',
  'with ZipFile(io.BytesIO(sys.stdin.buffer.read())) as src, ZipFile(buf,"w") as dst:',
  ' for file in src.namelist():',
  '  if file not in ("a.xhtml", "b.xhtml"): dst.writestr(file,src.read(file))',
  'sys.stdout.buffer.write(buf.getvalue())',
].join('\n')], { input: epub });
const fontName = 'Synthetic.otf';
const fontId = 'anxFont_' + createHash('sha1').update(fontName).digest('hex').slice(0, 12);
let font = await readFile('assets/fonts/SourceHanSerifSC-Regular.otf');
const hash = (bytes) => createHash('sha256').update(bytes).digest('hex');
const originCfi = 'epubcfi(/6/4!/4/2,/1:1800,/1:1815)';
const book = {
  title: '并行开书检查', author: '离线样例', bookKey: 'example', format: 'epub',
  filePath: 'book.epub', fileSha256: hash(large), fileSizeBytes: large.length,
  hasFile: true, isDeleted: false, hasCover: false, groupKey: '', tagKeys: [],
  lastReadPosition: originCfi, readingPercentage: 0.53, progressHlc: 'v1', serverSeq: 1,
  progressUpdateTimeIso: new Date(0).toISOString(), createTimeIso: new Date(0).toISOString(),
  totalReadingSeconds: 0, rating: 0, noteCount: 0, conflictNoteCount: 0,
};
let data = large, scenario = 'offline', holdMetadata, browser;
const requests = [], opens = [], progress = [], times = [], errors = [];
try {
  await dev.listen();
  const origin = 'http://127.0.0.1:' + dev.httpServer.address().port;
  browser = await chromium.launch({
    executablePath: process.env.CHROME,
    args: ['--disable-gpu', '--disable-background-networking', '--no-sandbox'],
  });
  const page = await browser.newPage({ viewport: { width: 390, height: 844 }, reducedMotion: 'reduce' });
  page.setDefaultTimeout(15_000);
  page.on('pageerror', (error) => { errors.push(error.message); console.error(error); });
  await page.addInitScript(() => {
    window.EventSource = class extends EventTarget {
      constructor() {
        super();
        window.eventStream = this;
        queueMicrotask(() => this.dispatchEvent(new Event('ready')));
      }
      close() {}
    };
    Object.defineProperty(navigator, 'deviceMemory', { configurable: true, value: 4 });
    window.handlers = [];
    window.readerEvents = [];
    window.addEventListener('message', (e) => {
      if (e.data?.__anxFoliate && e.data.type === 'hostCall') window.handlers.push(e.data.name);
      if (e.data?.__anxFoliate && e.data.type === 'event') window.readerEvents.push(e.data.name);
    });
    const blob = Response.prototype.blob;
    Response.prototype.blob = function () {
      if (this.url.includes('/file/book.epub')) throw Error('Simulated disk-backed response.blob failure');
      return blob.call(this);
    };
  });
  await page.route('**/*', async (route) => {
    const req = route.request();
    const url = new URL(req.url());
    if (url.origin !== origin) return route.abort();
    const path = url.pathname;
    if (!path.startsWith('/api/')) return route.continue();
    requests.push(path);
    if (path === '/api/auth/me')
      return route.fulfill({ json: { deviceId: 'test', libraryId: 'fixture', generation: '1' } });
    if (process.env.OPENING_FONT) {
      if (path === '/api/preferences/values/appearance')
        return route.fulfill({ json: { values: { interfaceFont: fontId }, conflicts: [] } });
      if (path === '/api/preferences/values/reading')
        return route.fulfill({ json: { values: { font: JSON.stringify({ name: fontId }) }, conflicts: [] } });
      if (path === '/api/assets/font')
        return route.fulfill({ json: { items: [{ name: fontName, sha256: hash(font) }] } });
      if (path === '/api/assets/font/' + fontName) {
        assert.equal(url.searchParams.get('v'), hash(font));
        return route.fulfill({ contentType: 'font/otf', body: font, headers: { etag: '"' + hash(font) + '"' } });
      }
    }
    if (path === '/api/services/config')
      return route.fulfill({ json: {
        ai: { activeProviderId: '', providers: [] },
        translate: { provider: 'ai', baseUrl: '', sourceLang: 'auto', targetLang: 'zh', defaultMode: 'off', stackedMobile: false },
        tts: { engine: 'browser', baseUrl: '', model: '', voice: '', speed: 1 },
      } });
    if (path === '/api/reading-data/replacements')
      return route.fulfill({ json: { items: [{ id: 'check', data: {
        find: 'Changed', replacement: 'Reflowed', regex: false, book: null, translation: false,
      } }] } });
    if (path === '/api/books') return route.fulfill({ json: { books: [book], latestSeq: book.serverSeq } });
    if (path === '/api/books/example') {
      if (holdMetadata) await holdMetadata;
      if (scenario === 'denied') return route.fulfill({ status: 403, json: { error: 'denied' } });
      if (scenario === 'gateway' || scenario === 'gateway404')
        return route.fulfill({ status: scenario === 'gateway' ? 403 : 404, contentType: 'text/html', body: '<p>Proxy</p>' });
      return route.fulfill({ json: book });
    }
    if (path === '/api/books/example/file/book.epub') {
      assert.equal(url.searchParams.get('libraryId'), 'fixture');
      assert.equal(url.searchParams.get('generation'), '1');
      if (scenario === 'offline') return route.abort('internetdisconnected');
      if (url.searchParams.get('v') !== book.fileSha256) return route.fulfill({ status: 409, json: {} });
      return route.fulfill({
        headers: { etag: '"' + book.fileSha256 + '"', 'content-length': String(data.length) },
        contentType: 'application/epub+zip', body: data,
      });
    }
    if (path.endsWith('/opened')) {
      opens.push(req.postDataJSON().readAt);
      return route.fulfill({ json: { lastReadAtIso: opens.at(-1), seq: ++book.serverSeq } });
    }
    if (path.endsWith('/reading-time')) {
      const row = req.postDataJSON();
      times.push(row.deltaSeconds);
      book.totalReadingSeconds += row.deltaSeconds;
      await page.evaluate((totalReadingSeconds) => {
        window.eventStream.dispatchEvent(new MessageEvent('sync', { data: JSON.stringify({
          seq: 4, sourceDevice: 'another', changes: [{ type: 'reading_time.updated', totalReadingSeconds, bookKey: 'example' }],
        }) }));
      }, book.totalReadingSeconds);
      return route.fulfill({ json: { totalReadingSeconds: book.totalReadingSeconds, seq: ++book.serverSeq } });
    }
    if (path.endsWith('/progress')) {
      const row = req.postDataJSON();
      progress.push(row);
      Object.assign(book, row, { progressHlc: 'v' + ++book.serverSeq, progressUpdateTimeIso: row.readAt });
      return route.fulfill({ json: book });
    }
    // Local lookup by edition only. Other AI and translation requests are unexpected.
    if (path === '/api/ai/passage-discussions' && req.method() === 'GET') {
      const params = url.searchParams;
      const source = [book].find(b => b.bookKey === params.get('bookKey'));
      if (!source || source.fileSha256 !== params.get('fileSha256') ||
          [...params.keys()].some(k => !['bookKey', 'fileSha256', 'page'].includes(k)))
        errors.push('Invalid local discussion lookup');
      return route.fulfill({ json: { questions: [] } });
    }
    if (path.startsWith('/api/ai/') || path.startsWith('/api/translate/')) errors.push(path);
    return route.fulfill({
      json: { payload: {}, values: {}, conflicts: [], items: [], notes: [], themes: [], groups: [], tags: [], books: [] },
    });
  });
  const files = () => requests.filter((path) => path.endsWith('/file/book.epub')).length;
  const retry = () => page.getByRole('button', { name: '重试', exact: true }).click();
  const ready = async (count) => {
    await page.waitForFunction(() => !!document.querySelector('iframe')?.contentWindow.reader?.view?.lastLocation?.cfi);
    await page.waitForFunction((count) => window.handlers.filter((name) => name === 'openBookFile').length === count, count);
    await page.waitForFunction(() => document.querySelector('button[title="并排阅读"]')?.disabled === false);
    const frame = page.locator('iframe').first();
    const info = await frame.evaluate(async (node) => {
      const w = node.contentWindow;
      const view = w.reader.view;
      const doc = view.renderer.getContents()[0].doc;
      await doc.fonts.ready;
      await new Promise((resolve) => requestAnimationFrame(() => requestAnimationFrame(resolve)));
      return {
        init: JSON.parse(new URL(node.src).searchParams.get('initialCfi')),
        cfi: view.lastLocation.cfi,
        content: doc.body.innerText.slice(0, 40),
        replacements: typeof w.replaceChapterText,
        preloaded: w.document.querySelectorAll('link[rel=modulepreload]').length,
      };
    });
    assert.equal(info.init, originCfi);
    assert.ok(info.cfi.startsWith('epubcfi(/6/4'));
    assert.equal(info.replacements, 'undefined');
    assert.equal(info.preloaded, 19);
    return info;
  };
  const shelf = async () => {
    await page.locator('header').getByRole('button', { name: '返回书架' }).click();
    await page.getByLabel('打开并行开书检查', { exact: true }).first().waitFor();
  };
  const reopen = async () => {
    let release;
    holdMetadata = new Promise((resolve) => { release = resolve; });
    const before = files();
    try {
      const validating = page.waitForRequest((req) => new URL(req.url()).pathname.endsWith('/file/book.epub'));
      await page.getByLabel('打开并行开书检查', { exact: true }).first().click();
      await validating;
      assert.equal(await page.locator('iframe').count(), 0, 'No frame before authoritative metadata');
    } finally {
      holdMetadata = undefined;
      release();
    }
    return before;
  };
  try {
    await page.goto(origin + '/read/example');
    await page.getByText('未能读取书籍原件，请检查连接后重试。').waitFor();
    assert.equal(files(), 1);
    data = Buffer.from('not an epub');
    book.fileSizeBytes = data.length;
    book.fileSha256 = hash(data);
    scenario = 'parse';
    await retry();
    await page.getByText('未能解析书籍，请检查原件格式或文件是否完整。').waitFor();
    assert.deepEqual([opens.length, progress.length], [0, 0]);
    data = noChapter;
    book.lastReadPosition = '';
    book.fileSizeBytes = data.length;
    book.fileSha256 = hash(data);
    await retry();
    await page.getByText('正文排版失败，未能显示这一章。').waitFor();
    assert.deepEqual([opens.length, progress.length], [0, 0]);
    data = large;
    book.fileSha256 = hash(data);
    book.fileSizeBytes = data.length;
    scenario = 'normal';
    book.lastReadPosition = originCfi;
    await retry();
    const first = await ready(4);
    assert.equal(files(), 4);
    assert.ok(first.content.includes('Line'));
    assert.deepEqual(progress, []);
    console.log('PASS offline, parse and layout failure, retry to original CFI with bounded bytes', book.fileSizeBytes);
    for (let i = 0; i < 3; i++) {
      await shelf();
      const before = await reopen();
      const result = await ready(i + 5);
      assert.equal(result.cfi, first.cfi);
      assert.equal(files() - before, 1);
    }
    console.log('PASS three warm reopens each validate once while metadata is pending, preserving the full CFI');
    await shelf();
    scenario = 'denied';
    await reopen();
    await page.getByText('未找到书籍或已失去访问权限，请核对当前书库。').waitFor();
    assert.equal(await page.locator('iframe').count(), 0);
    assert.equal(opens.length, 4);
    assert.deepEqual(progress, []);
    scenario = 'gateway';
    await retry();
    await page.getByText('未能获取最新书籍信息，请检查连接后重试。').waitFor();
    assert.equal(await page.locator('iframe').count(), 0);
    assert.equal(opens.length, 4);
    data = makeEpub('Changed');
    book.fileSizeBytes = data.length;
    book.fileSha256 = hash(data);
    scenario = 'normal';
    await retry();
    const updated = await ready(8);
    assert.ok(updated.content.includes('Changed'));
    assert.deepEqual(progress, []);
    console.log('PASS denied metadata hides the cached edition, retry switches to the confirmed new file');
    if (process.env.OPENING_FONT) {
      const loaded = async (previous = '') => {
        await page.waitForFunction(([fontName, previous]) => {
          const ui = document.documentElement.style.getPropertyValue('--anx-ui-font');
          const doc = document.querySelector('iframe').contentWindow.reader.view.renderer.getContents()[0]?.doc;
          return ui.startsWith('AnxUI') && ui !== previous &&
            [...doc.fonts].some((face) => face.status === 'loaded' && face.family.includes(fontName));
        }, [fontName, previous]);
        return page.evaluate(() => document.documentElement.style.getPropertyValue('--anx-ui-font'));
      };
      const count = () => requests.filter((path) => path === '/api/assets/font/' + fontName).length;
      const signal = () => page.evaluate(() => window.eventStream.dispatchEvent(new MessageEvent('sync', {
        data: JSON.stringify({ seq: 45, sourceDevice: 'another', changes: [{ type: 'asset.updated', kind: 'font' }] }),
      })));
      const previous = await loaded();
      assert.equal(count(), 1);
      font = Buffer.from('not a font');
      const failed = page.waitForResponse((response) => response.url().includes('/api/assets/font/' + fontName));
      await signal();
      await failed;
      await delay(350);
      assert.equal(await loaded(), previous);
      assert.equal(count(), 2);
      font = await readFile('assets/fonts/SourceHanSerifSC-Bold.otf');
      await signal();
      await loaded(previous);
      assert.equal(count(), 3);
      console.log('PASS one request for UI and book across reopens, bad replacement keeps the old face, new version applies once');
    }
    if (process.env.OPENING_CLOCK) {
      const since = Date.now();
      for (const [seconds, index] of [[34, 0], [62, 1]]) {
        await delay(Math.max(0, seconds * 1000 - (Date.now() - since)));
        assert.ok(times.length >= index + 1, 'Expected a real time checkpoint');
        const duration = await page.evaluate(async (index) => {
          const reader = document.querySelector('iframe').contentWindow.reader;
          const start = performance.now();
          await reader.view.goTo(index);
          const { doc } = reader.view.renderer.getContents()[0];
          await doc.fonts.ready;
          await new Promise((resolve) => requestAnimationFrame(() => requestAnimationFrame(resolve)));
          return { ms: Math.round(performance.now() - start), cfi: reader.view.lastLocation.cfi };
        }, index);
        assert.ok(duration.cfi.startsWith('epubcfi(/6/' + (index + 1) * 2));
        console.log('PASS chapter change after', seconds, 'seconds, measured ms', duration.ms, 'time writes', times);
      }
    }
    assert.equal(requests.filter((path) => path.includes('/reading-data/replacements')).length, 0);
    assert.equal(await page.evaluate(() => window.handlers.includes('replaceChapterText')), false);
    assert.deepEqual(errors, []);
    console.log('PASS no empty rule requests, no replacement bridge calls, no AI requests');
    if (process.env.OPENING_FONT) {
      // Open the same retained settings route used by the in-book chat,
      // without creating a conversation or making any AI requests.
      await page.setViewportSize({ width: 1280, height: 900 });
      await page.evaluate(() => {
        window.originalFrame = document.querySelector('iframe');
        const state = { key: 'settings', idx: history.state.idx + 1,
          usr: { chatReturn: history.state.key ?? 'default', settingsChild: true } };
        history.pushState(state, '', '/settings?section=ai');
        dispatchEvent(new PopStateEvent('popstate', { state }));
      });
      const settings = page.getByRole('dialog', { name: '对话所需设置' });
      await settings.getByRole('button', { name: '存储', exact: true }).click();
      await settings.getByRole('button', { name: '清理浏览器缓存', exact: true }).click();
      await settings.getByText('已向浏览器发送清理请求', { exact: false }).waitFor();
      await page.goBack();
      await page.goBack();
      await settings.waitFor({ state: 'hidden' });
      const active = await page.evaluate(() => {
        const name = document.documentElement.style.getPropertyValue('--anx-ui-font').split(',')[0];
        return document.querySelector('iframe') === window.originalFrame &&
          [...document.fonts].some((face) => face.family === name && face.status === 'loaded');
      });
      assert.equal(active, true);
      const before = files();
      await page.evaluate(async () => (await import('/src/reader/ruleSelection.ts')).enableRule('check', true));
      await page.waitForFunction(() => {
        const frame = document.querySelector('iframe');
        const doc = frame?.contentWindow.reader?.view?.renderer?.getContents()[0]?.doc;
        return frame !== window.originalFrame && doc?.body?.innerText.includes('Reflowed') &&
          document.querySelector('button[title="并排阅读"]')?.disabled === false;
      });
      assert.equal(files() - before, 1);
      assert.equal(await page.locator('[role="alert"]').filter({ hasText: '书籍原件已变化' }).count(), 0);
      assert.deepEqual(errors, []);
      console.log('PASS storage settings retained book and installed UI font, rule reflow reopened the same edition once');
    }
    // Start a new visit carrying a stale node from a valid chapter. The
    // mock server never repairs it. Only an actual turn may replace it.
    await shelf();
    await page.setViewportSize({ width: 1100, height: 850 });
    const invalid = 'epubcfi(/6/4!/4/9000/1:1)';
    Object.assign(book, { lastReadPosition: invalid, readingPercentage: 0.53, progressHlc: 'bad', serverSeq: ++book.serverSeq });
    const previousWrites = progress.length;
    const previousOpens = opens.length;
    const failedPosition = () => page.getByText('未能定位到指定位置，原阅读进度已保留。').waitFor();
    const button = (name) => page.getByRole('button', { name, exact: true });
    const checkTarget = async (target) => {
      await page.waitForFunction(() => document.querySelector('button[title="并排阅读"]')?.disabled === false);
      const initial = await page.locator('iframe').first().evaluate((node) =>
        JSON.parse(new URL(node.src).searchParams.get('initialCfi')));
      assert.equal(initial, target);
    };
    await page.goto(origin + '/read/example');
    await failedPosition();
    await retry();
    await page.waitForFunction(() => window.readerEvents.filter((name) => name === 'onFrameError').length >= 2);
    await failedPosition();
    assert.deepEqual([opens.length, progress.length], [previousOpens, previousWrites]);
    assert.deepEqual(await page.evaluate(() => window.readerEvents.filter((name) =>
      ['onLoadEnd', 'onRelocated', 'onReadingPosition'].includes(name))), []);
    await button('从头打开').click();
    await checkTarget('');
    await page.setViewportSize({ width: 1050, height: 830 });
    await delay(1650);
    await shelf();
    assert.equal(book.lastReadPosition, invalid);
    assert.equal(progress.length, previousWrites);
    await page.getByLabel('打开并行开书检查', { exact: true }).first().click();
    await failedPosition();
    await button('从头打开').click();
    await checkTarget('');
    const saved = page.waitForResponse((response) => new URL(response.url()).pathname.endsWith('/progress'));
    await page.getByTitle('下一页 (→)').click();
    await saved;
    assert.equal(progress.length, previousWrites + 1);
    const newPosition = book.lastReadPosition;
    assert.ok(newPosition.startsWith('epubcfi(/6/2'));
    assert.equal(newPosition, await page.locator('iframe').first().evaluate((frame) =>
      frame.contentWindow.reader.view.lastLocation.cfi));
    await shelf();
    await page.getByLabel('打开并行开书检查', { exact: true }).first().click();
    await checkTarget(newPosition);
    console.log('PASS retry and recovery leave stale progress intact on resize and exit, first real turn updates next open');
    await page.goto(origin + '/read/example?cfi=' + encodeURIComponent(invalid));
    await failedPosition();
    await button('返回原进度').click();
    await checkTarget(newPosition);
    assert.equal(progress.length, previousWrites + 1);
    console.log('PASS stale explicit citation can return to the saved book cursor without replacing it');
    const quoted = 'epubcfi(/6/4!/4/2,/1:0,/1:1)';
    const openQuote = async (content) => {
      await page.goto(origin + '/');
      await page.getByLabel('打开并行开书检查', { exact: true }).first().waitFor();
      await page.evaluate(async ({ cfi, content }) => {
        const { rememberNotes } = await import('/src/reader/readerReturn.ts');
        const notesPage = rememberNotes('fixture', { passage: { bookKey: 'example', cfi, content } });
        const state = { key: 'quote', idx: history.state.idx + 1, usr: { notesPage } };
        history.pushState(state, '', '/read/example?cfi=' + encodeURIComponent(cfi));
        dispatchEvent(new PopStateEvent('popstate', { state }));
      }, { cfi: quoted, content });
    };
    await openQuote('obsolete excerpt');
    await failedPosition();
    assert.equal(await page.locator('iframe').first().evaluate((node) =>
      new URL(node.src).searchParams.get('initialTargetText')), 'null');
    assert.equal(progress.length, previousWrites + 1);
    await button('返回原进度').click();
    await checkTarget(newPosition);
    console.log('PASS matching address with stale quotation leaves the previous progress available');
    // Keep an actual DOM selection, not just the current URL, through a
    // failed background metadata refresh. A confirmed denial must close it.
    const recheck = async (status) => {
      const response = page.waitForResponse((r) =>
        new URL(r.url()).pathname === '/api/books/example' && r.status() === status);
      await page.evaluate(() => window.eventStream.dispatchEvent(new MessageEvent('sync', {
        data: JSON.stringify({ seq: 90, sourceDevice: 'another', changes: [{ type: 'book.updated', bookKey: 'example' }] }),
      })));
      await response;
    };
    await page.evaluate(() => {
      const frame = window.originalFrame = document.querySelector('iframe');
      const view = frame.contentWindow.reader.view;
      const selection = view.lastLocation.range.startContainer.ownerDocument.getSelection();
      selection.removeAllRanges();
      selection.addRange(view.lastLocation.range.cloneRange());
      window.selectedText = selection.toString();
    });
    scenario = 'gateway404';
    await recheck(404);
    await delay(350);
    assert.equal(await page.evaluate(() => {
      const frame = document.querySelector('iframe');
      if (!frame || frame !== window.originalFrame) return false;
      const range = frame.contentWindow.reader.view.lastLocation.range;
      return !!window.selectedText && range.startContainer.ownerDocument.getSelection().toString() === window.selectedText;
    }), true);
    scenario = 'denied';
    await recheck(403);
    await page.getByText('未找到书籍或已失去访问权限，请核对当前书库。').waitFor();
    assert.equal(await page.locator('iframe').count(), 0);
    assert.equal(progress.length, previousWrites + 1);
    assert.deepEqual(errors, []);
    console.log('PASS background HTML 404 preserves the reader and selection, confirmed 403 closes it');
    scenario = 'normal';
    await openQuote('b');
    await checkTarget(quoted);
    await delay(1750);
    assert.equal(book.lastReadPosition, quoted);
    assert.equal(progress.length, previousWrites + 2);
    assert.deepEqual(errors, []);
    console.log('PASS verified quotation at the same address opens and records the explicit target');

  } catch (error) {
    console.error(await page.locator('body').innerText().then((text) => text.slice(0, 400)));
    console.error({ files: files(), opens: opens.length, progress: progress.length, errors });
    throw error;
  }
} finally {
  await browser?.close();
  await dev.close();
  await rm(cacheDir, { recursive: true, force: true });
}

// Run from the repository root with CHROME, PLAYWRIGHT, dart and pdftoppm.
// Vite serves the reader. Every API response and both books are synthetic.
import assert from 'node:assert/strict';
import { execFileSync } from 'node:child_process';
import { mkdtemp, readFile, rm } from 'node:fs/promises';
import { tmpdir } from 'node:os';
import { join, resolve } from 'node:path';
import { createServer } from '../web_client/node_modules/vite/dist/node/index.js';
import { epub } from './cloud_browser_epub_fixture.mjs';
import { createMockState } from './cloud_browser_mock_state.mjs';

const { chromium, webkit } = await import(process.env.PLAYWRIGHT || 'playwright-core');
const wk = process.env.ENGINE === 'webkit';
const root = await mkdtemp(join(tmpdir(), 'anx-drafts-'));
const errors = [],
  sent = [],
  saved = [];
let server, browser, page;
try {
  const sample = join(root, 'sample.pdf');
  execFileSync('dart', ['server/test/pdf_fixture.dart', sample]);
  const pdf = await readFile(sample);
  const thumbnail = execFileSync('pdftoppm', [
    '-f',
    '2',
    '-l',
    '2',
    '-singlefile',
    '-png',
    '-scale-to',
    '640',
    sample,
  ]);
  server = await createServer({
    root: resolve('web_client'),
    cacheDir: join(root, 'vite'),
    logLevel: 'error',
    server: { host: '127.0.0.1', port: 0, proxy: false, hmr: false, watch: null },
  });
  await server.listen();
  const url = 'http://127.0.0.1:' + server.httpServer.address().port;
  browser = await (wk ? webkit : chromium).launch({
    executablePath: process.env.CHROME,
    args: wk ? [] : ['--disable-gpu', '--no-sandbox'],
  });
  console.log(wk ? 'WebKit' : 'Chromium', browser.version());
  page = await browser.newPage({ viewport: { width: 390, height: 844 } });
  page.setDefaultTimeout(12000);
  page.on('pageerror', (error) => {
    errors.push(error.stack ?? error.message);
    console.error('Page error', page.url(), error.stack ?? error.message);
  });
  await page.addInitScript(() => {
    window.EventSource = class extends EventTarget {
      close() {}
    };
  });
  let libraryId = 'demo',
    generation = '1',
    fileSha256 = 'same';
  const mockState = createMockState();
  let rejectNote = false, interrupted = 0;
  await page.route('**/*', (route) => {
    const req = route.request(),
      { origin, pathname } = new URL(req.url());
    if (origin !== url) return route.abort();
    if (!pathname.startsWith('/api/')) return route.continue();
    if (pathname === '/api/web/state') {
      if (!interrupted && req.postData()?.includes('断线时未确认的草稿')) {
        interrupted++;
        return route.abort('failed');
      }
      return mockState(route);
    }
    if (pathname === '/api/auth/me')
      return route.fulfill({ json: { deviceId: 'test', libraryId, generation } });
    if (pathname === '/api/pdf/pdf/thumbnail/2')
      return route.fulfill({ contentType: 'image/png', body: thumbnail });
    if (pathname.endsWith('.epub')) return route.fulfill({ contentType: 'application/epub+zip', body: epub });
    if (pathname.endsWith('.pdf')) return route.fulfill({ contentType: 'application/pdf', body: pdf });
    if (/^\/api\/books\/\w+$/.test(pathname)) {
      const bookKey = pathname.split('/').pop(),
        format = bookKey === 'pdf' ? 'pdf' : 'epub';
      return route.fulfill({
        json: {
          title: 'Book',
          bookKey,
          format,
          fileSha256,
          filePath: 'book.' + format,
          progressHlc: 'test',
          hasFile: true,
          lastReadPosition: '',
          readingPercentage: 0,
          progressUpdateTimeIso: new Date(0).toISOString(),
        },
      });
    }
    if (pathname.endsWith('/opened'))
      return route.fulfill({ json: { lastReadAtIso: new Date().toISOString() } });
    if (pathname.endsWith('/reading-time'))
      return route.fulfill({ json: { ok: true, seq: 1, totalReadingSeconds: 30 } });
    if (pathname.endsWith('/progress'))
      return route.fulfill({ json: { ...req.postDataJSON(), progressHlc: 'test' } });
    if (pathname.endsWith('/notes')) {
      const bookKey = pathname.split('/')[3];
      if (req.method() === 'POST') {
        if (rejectNote) return route.fulfill({ status: 400, json: { error: 'invalid_note', message: '合成拒绝' } });
        const data = req.postDataJSON();
        sent.push(data);
        const note = {
          ...data,
          noteKey: 'n' + sent.length,
          bookKey,
          isThought: true,
          thoughtId: data.clientThoughtId,
          updateTimeIso: new Date().toISOString(),
          serverSeq: sent.length,
        };
        saved.push(note);
        return route.fulfill({ json: note });
      }
      return route.fulfill({ json: { notes: saved.filter((n) => n.bookKey === bookKey) } });
    }
    if (req.method() === 'GET' && ['/api/ai/turns', '/api/ai/passage-discussions'].includes(pathname))
      return route.fulfill({ json: { turns: [], discussions: [] } });
    if (pathname.startsWith('/api/ai/')) errors.push('Unexpected model API: ' + pathname);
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
  const snap = async (name) => {
    assert(await page.evaluate(() => document.documentElement.scrollWidth <= innerWidth));
    if (process.env.EVIDENCE) await page.screenshot({ path: join(process.env.EVIDENCE, name + '.png') });
  };
  const button = (name) => page.getByRole('button', { name, exact: true });
  const thought = page.getByTestId('thought-input');
  const resume = page.getByRole('button', { name: /^继续想法草稿/ });
  const region = page.getByRole('button', { name: /^继续框选草稿/ });
  const flush = () => page.evaluate(async () => (await import('/src/api/cloudState.ts')).cloudState.flush());
  const open = async (id = 'epub') => {
    if (page.url().startsWith(url)) await flush();
    await page.goto(url + '/read/' + id);
    if (id === 'pdf') await page.locator('[data-pdf-page] canvas').waitFor();
    else
      await page.waitForFunction(
        () => document.querySelector('iframe')?.contentWindow.reader?.view?.lastLocation?.cfi,
      );
  };
  const submit = async (btn) => {
    const req = page.waitForRequest(
      (r) => new URL(r.url()).pathname.endsWith('/notes') && r.method() === 'POST',
    );
    await btn.click();
    const payload = (await req).postDataJSON();
    await page.waitForFunction(async (text) => {
      const { cloudState } = await import('/src/api/cloudState.ts');
      return !cloudState.keys().some((key) =>
        key.startsWith('["draft.') && cloudState.getItem(key)?.includes(text));
    }, payload.readerNote);
    await flush();
    return payload;
  };
  await open();
  const expected = await page.evaluate(() => {
    const w = document.querySelector('iframe').contentWindow;
    const view = w.reader.view;
    const { doc, index } = view.renderer.getContents()[0];
    const range = doc.createRange();
    range.setStart(doc.querySelector('p').firstChild, 2);
    range.setEnd(doc.querySelector('p').firstChild, 35);
    const selection = { text: range.toString(), cfi: view.getCFI(index, range) };
    w.flutter_inappwebview.callHandler('onSelectionEnd', { ...selection, left: 0.1, bottom: 0.3 });
    return selection;
  });
  await button('写想法').click();
  await thought.fill('未发的第一楼');
  await flush();
  assert(!(await page.evaluate(() => JSON.stringify([localStorage, sessionStorage]))).includes('未发的第一楼'));
  await page.evaluate(() => {
    localStorage.clear();
    sessionStorage.clear();
  });
  await open('other');
  assert.equal(await resume.count(), 0);
  for (const [lib, gen, sha] of [
    ['B', '1', 'same'],
    ['demo', '2', 'same'],
    ['demo', '1', 'new'],
  ]) {
    libraryId = lib;
    generation = gen;
    fileSha256 = sha;
    await open();
    assert.equal(await resume.count(), 0);
  }
  fileSha256 = 'same';
  await open();
  await resume.waitFor();
  await snap('epub-resume');
  await resume.click();
  assert.equal(await thought.inputValue(), '未发的第一楼');
  assert((await page.locator('aside').innerText()).includes(expected.text));
  assert.equal(sent.length, 0);
  rejectNote = true;
  await button('发送想法').click();
  await page.getByText('合成拒绝 文字留在输入框。').waitFor();
  assert.equal(await thought.inputValue(), '未发的第一楼');
  assert.equal(sent.length, 0);
  rejectNote = false;
  await open();
  await resume.click();
  assert.equal(await thought.inputValue(), '未发的第一楼');
  console.log('PASS rejected note did not consume the cloud draft or queue it for later');
  await thought.fill('断线时未确认的草稿');
  await page.waitForFunction(async () => !(await import('/src/api/cloudConnection.ts')).cloudAvailable());
  await thought.waitFor({ state: 'hidden' });
  assert.equal(interrupted, 1);
  assert.equal(sent.length, 0);
  await button('重新连接').click();
  await resume.click();
  assert.equal(await thought.inputValue(), '断线时未确认的草稿');
  assert.equal(interrupted, 1);
  await flush();
  await page.reload({ waitUntil: 'domcontentloaded' });
  await resume.click();
  assert.equal(await thought.inputValue(), '断线时未确认的草稿');
  assert.equal(sent.length, 0);
  console.log('PASS reconnect reconciles the interrupted draft without sending a note');
  await thought.fill('未发的第一楼，继续补写');
  const post = await submit(button('发送想法'));
  assert.equal(post.readerNote, '未发的第一楼，继续补写');
  assert.equal(post.cfi, expected.cfi);
  assert.equal(post.content, expected.text);
  assert.equal(await button('回复').count(), 0);
  await thought.fill('第二条想法草稿');
  await flush();
  await open();
  await resume.click();
  assert.equal(await thought.inputValue(), '第二条想法草稿');
  const next = await submit(button('发送想法'));
  assert.equal(next.cfi, expected.cfi);
  assert.equal(next.content, expected.text);
  assert.equal(next.replyTo, undefined);
  await open();
  assert.equal(await resume.count(), 0);
  console.log('PASS next message resumed at the same passage without a parent and cleared after submit');
  console.log(
    'PASS EPUB first post, cloud draft, library/generation/book/file isolation, original quote and CFI after reload',
  );

  await open('pdf');
  const jump = page.getByLabel('跳转页码');
  await jump.fill('2');
  await jump.press('Enter');
  const span = page.locator('[data-pdf-offset]').filter({ hasText: '海上明月海上明月' });
  await span.evaluate((el) => {
    const range = document.createRange();
    range.setStart(el.firstChild, 4);
    range.setEnd(el.firstChild, 8);
    getSelection().removeAllRanges();
    getSelection().addRange(range);
    el.dispatchEvent(new MouseEvent('mouseup', { bubbles: true }));
  });
  await page.getByTitle('写想法', { exact: true }).click();
  await thought.fill('第二处');
  await button('关闭想法面板').click();
  const draw = async (n) => {
    await page.getByTestId('pdf-region-mode-btn').click();
    const box = await page.getByTestId('pdf-region-layer-' + n).boundingBox();
    await page.mouse.move(box.x + box.width * 0.2, box.y + box.height * 0.15);
    await page.mouse.down();
    await page.mouse.move(box.x + box.width * 0.8, box.y + box.height * 0.55, { steps: 10 });
    await page.mouse.up();
  };
  await draw(2);
  const caption = page.getByPlaceholder('区域标题/摘录摘要');
  const body = page.getByPlaceholder(/写下你的想法（可选/);
  await caption.fill('新的区域标题');
  await open('pdf');
  await region.click();
  assert.equal(await caption.inputValue(), '新的区域标题');
  assert.equal(await body.inputValue(), '');
  await button('嫩芽绿').click();
  await body.fill('框内草稿');
  fileSha256 = 'replacement';
  await open('pdf');
  assert.equal(await region.count(), 0);
  assert.equal(await resume.count(), 0);
  fileSha256 = 'same';
  await open('pdf');
  await region.waitFor();
  await snap('pdf-drafts');
  await region.click();
  await page.waitForFunction(() => document.querySelector('img[alt="第 2 页框选区域"]')?.naturalWidth > 0);
  await snap('pdf-region');
  assert.equal(await caption.inputValue(), '新的区域标题');
  assert.equal(await body.inputValue(), '框内草稿');
  assert.equal(await button('嫩芽绿').getAttribute('aria-pressed'), 'true');
  await button('稍后继续').click();
  await resume.click();
  assert.equal(await thought.inputValue(), '第二处');
  assert((await page.locator('aside').innerText()).includes('海上明月'));
  page.once('dialog', (d) => d.dismiss());
  await button('丢弃草稿').click();
  assert.equal(await thought.inputValue(), '第二处');
  page.once('dialog', (d) => d.accept());
  await button('丢弃草稿').click();
  await button('关闭想法面板').click();
  assert.equal(await resume.count(), 0);
  await region.click();
  const note = await submit(page.getByTestId('pdf-region-save-btn'));
  assert.equal(note.color, '81C784');
  assert.equal(note.content, '新的区域标题');
  assert.equal(note.readerNote, '框内草稿');
  assert(note.cfi.startsWith('pdf-rect:v1:p=2&r='));
  const rect = note.cfi.split('&r=')[1].split(',').map(Number);
  assert(rect.every((n, i) => Math.abs(n - [0.2, 0.15, 0.8, 0.55][i]) < 0.015));
  await open('pdf');
  assert.equal(await region.count(), 0);
  assert.equal(await resume.count(), 0);
  assert.equal(sent.length, 3);
  console.log(
    'PASS PDF selection, multiple drafts, discard, page and region ' +
      note.cfi +
      ', caption, color, body and cleanup',
  );
  await draw(Number(await jump.inputValue()));
  await button('珊瑚红').click();
  await button('稍后继续').click();
  await open('pdf');
  await region.click();
  assert.equal(await button('珊瑚红').getAttribute('aria-pressed'), 'true');
  page.once('dialog', (d) => d.accept());
  await button('丢弃草稿').click();
  await open('pdf');
  assert.equal(await region.count(), 0);
  console.log('PASS region thumbnail, caption-only and color-only drafts, explicit region discard');

  await page.evaluate(
    async ({ cfi, rect }) => {
      const { libraryStorageKey } = await import('/src/api/client.ts');
      const seed = (parts, text) =>
        localStorage.setItem(libraryStorageKey('draft.' + JSON.stringify(parts)), text);
      seed(['thought', 'epub', cfi, ''], '旧选文正文');
      seed(['pdf-region', 'pdf', rect], '旧框选正文');
      seed(['thought', 'other', cfi, ''], '另一本书');
      seed(['ai', 'pdf', rect], '非批注');
    },
    { cfi: expected.cfi, rect: note.cfi },
  );
  for (const id of ['pdf', 'epub']) {
    await open(id);
    assert.equal(await page.locator('summary').filter({ hasText: '取回旧草稿' }).count(), 0);
    assert.equal(await resume.count(), 0);
    assert.equal(await region.count(), 0);
    const entries = await page.evaluate(async () => {
      const { cloudState } = await import('/src/api/cloudState.ts');
      return cloudState.keys().map((key) => cloudState.getItem(key));
    });
    assert(!JSON.stringify(entries).match(/旧框选正文|旧选文正文/));
  }
  assert.equal(sent.length, 3);
  assert.equal(interrupted, 1);
  assert.deepEqual(errors, []);
  console.log('PASS old browser drafts are ignored without recovery prompts or uploads');
} catch (error) {
  console.error(
    errors,
    await page
      ?.locator('body')
      .innerText()
      .catch(() => ''),
  );
  throw error;
} finally {
  await browser?.close();
  await server?.close();
  await rm(root, { recursive: true, force: true });
}

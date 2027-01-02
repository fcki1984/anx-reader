// Disposable browser, local Vite and a four-page synthetic PDF. No real library or service.
import { pinPdfToolbar, pdfTool } from './cloud_browser_pdf_tools.mjs';
import assert from 'node:assert/strict';
import { mkdir } from 'node:fs/promises';
import { resolve } from 'node:path';
import { setTimeout as delay } from 'node:timers/promises';
import { createServer } from '../web_client/node_modules/vite/dist/node/index.js';
import { createMockState } from './cloud_browser_mock_state.mjs';
import { makePdf } from './cloud_browser_pdf_fixture.mjs';
const engine = process.env.ENGINE === 'webkit' ? 'webkit' : 'chromium';
const playwright = await import(process.env.PLAYWRIGHT_CORE || 'playwright-core');
const evidence = process.env.EVIDENCE;
const dev = await createServer({
  root: resolve(process.env.REFERENCE_WEB_ROOT || 'web_client'),
  ...(process.env.REFERENCE_CACHE ? { cacheDir: process.env.REFERENCE_CACHE } : {}),
  server: { host: '127.0.0.1', port: 0, hmr: false, proxy: { '/api': { bypass: () => false } } },
  logLevel: 'error',
});
const pdf = makePdf({ twoSpreads: true, selectionSamples: true });
const book = {
  title: 'Synthetic PDF • Long unbroken title '.repeat(8),
  format: 'pdf',
  bookKey: 'pdf',
  filePath: 'sample.pdf',
  fileSha256: 'testsha',
  fileSizeBytes: pdf.length,
  hasFile: true,
  progressHlc: 'test-hlc',
  lastReadPosition: '',
  readingPercentage: 0,
  progressUpdateTimeIso: new Date(0).toISOString(),
};
const errors = [];
let browser, page;
try {
  if (evidence) await mkdir(evidence, { recursive: true });
  await dev.listen();
  const origin = 'http://127.0.0.1:' + dev.httpServer.address().port;
  browser = await (playwright.default ?? playwright)[engine].launch({
    executablePath: process.env.CHROME,
    args: engine === 'webkit' ? [] : ['--disable-gpu', '--no-sandbox'],
  });
  console.log(engine, browser.version());
  page = await browser.newPage({
    viewport: { width: 390, height: 844 },
    reducedMotion: 'reduce',
    hasTouch: true,
  });
  page.setDefaultTimeout(7500);
  page.setDefaultNavigationTimeout(30000);
  page.on('pageerror', (e) => errors.push(e.message));
  await page.addInitScript(() => {
    window.spoken = [];
    Object.defineProperty(window, 'speechSynthesis', { value: {
      getVoices: () => [{ name: 'Local English', voiceURI: 'test', localService: true, lang: 'en-US' }],
      cancel() {}, pause() {}, resume() {},
      speak: utterance => window.spoken.push(utterance.text),
    } });
    window.SpeechSynthesisUtterance = class {
      constructor(text) { this.text = text; }
    };
    Object.defineProperty(navigator, 'clipboard', { configurable: true, value: {
      writeText: async value => { window.fixtureClipboard = value; },
    } });
    window.EventSource = class extends EventTarget {
      constructor() {
        super();
        setTimeout(() => this.dispatchEvent(new Event('ready')), 5);
      }
      close() {}
    };
  });
  const state = createMockState();
  const prefs = {};
  const bookmarks = [];
  let notesUnavailable = false;
  let corrected = false;
  let service = 'missing';
  const ocrWrites = [];
  let seq = 0;
  await page.route('**/*', (route) => {
    const req = route.request(),
      u = new URL(req.url()),
      p = u.pathname;
    if (u.origin !== origin) {
      errors.push('Unexpected request outside fixture');
      return route.abort();
    }
    if (!p.startsWith('/api/')) return route.continue();
    if (p === '/api/pdf/pdf/block/0' || p.endsWith('.pdf'))
      return route.fulfill({
        contentType: 'application/pdf',
        body: pdf,
        headers: { etag: '"testsha-0-' + pdf.length + '"' },
      });
    if (p === '/api/auth/me')
      return route.fulfill({ json: { deviceId: 'mock', libraryId: 'temp', generation: 'first' } });
    if (p === '/api/services/config') return route.fulfill({ json: { revision: 1, tts: { engine: 'browser', speed: 1 } } });
    if (p === '/api/ai/turns') return route.fulfill({ json: { turns: [] } });
    if (p === '/api/web/state') return state(route);
    if (p === '/api/books/pdf/preferences') {
      if (req.method() === 'PATCH') Object.assign(prefs, req.postDataJSON().patch);
      return route.fulfill({ json: { verified: true, values: prefs, revision: String(++seq) } });
    }
    if (p === '/api/books/pdf/opened') return route.fulfill({ json: { lastReadAtIso: new Date().toISOString() } });
    if (p === '/api/books/pdf/reading-time') return route.fulfill({ json: { ok: true, seq: ++seq, totalReadingSeconds: 1 } });
    if (p === '/api/books/pdf/notes') {
      if (req.method() === 'GET' && notesUnavailable) return route.fulfill({ status: 404, json: { error: 'missing' } });
      if (req.method() === 'GET') return route.fulfill({ json: { notes: bookmarks } });
      const note = { ...req.postDataJSON(), bookKey: 'pdf', noteKey: 'mark', serverSeq: ++seq, createTimeIso: new Date().toISOString() };
      bookmarks.push(note);
      return route.fulfill({ json: note });
    }
    if (p === '/api/notes/mark' && req.method() === 'DELETE') {
      bookmarks.length = 0;
      return route.fulfill({ json: { ok: true, noteKey: 'mark', seq: ++seq } });
    }
    if (p === '/api/books/pdf') return route.fulfill({ json: book });
    if (p === '/api/pdf/engines') return route.fulfill({
      json: { locked: service === 'locked', engines: service === 'ready'
        ? [{ name: 'rapid', label: 'RapidOCR', scope: 'test' }] : [] },
    });
    if (p === '/api/pdf/pdf/corrections') return route.fulfill({ json: {
      id: 'pdf', items: corrected ? [{ id: 'pdf/1', revision: '1', data: {
        lines: [{ text: 'abcdefg', box: [.1, .2, .5, .25] }],
      } }] : [],
    } });
    if (p.startsWith('/api/pdf/') && req.method() !== 'GET') ocrWrites.push(p);
    if (p.endsWith('/progress')) return route.fulfill({ json: { ...book, ...req.postDataJSON() } });
    return route.fulfill({
      json: {
        payload: {},
        values: {},
        conflicts: [],
        items: [],
        notes: [],
        themes: [],
        sessions: [],
        groups: [],
        tags: [],
        books: [],
        engines: [],
      },
    });
  });
  const title = (name) => page.getByTitle(name, { exact: true });
  const button = (name) => page.getByRole('button', { name, exact: true });
  const snap = async (name) => {
    if (evidence) await page.screenshot({ path: resolve(evidence, name + '.png') });
  };
  const frame = page.locator('[data-pdf-viewport]');
  const header = page.locator('.anx-pdf header');
  const footer = page.locator('.anx-pdf footer');
  const warning = page.locator('[data-reading-alert="warning"]');
  const region = page.getByTestId('pdf-region-mode-btn');
  const firstLink = title('转到 PDF 链接位置');
  const go = page.getByLabel('跳转页码');
  const pageNumber = async (n) => page.locator('[data-pdf-page="' + n + '"] canvas').waitFor();
  const ensureHit = async (controls) => {
    assert((await controls.count()) > 0);
    const blocked = await controls.evaluateAll((els) =>
      els
        .filter((el) => {
          const r = el.getBoundingClientRect();
          return !el.contains(document.elementFromPoint(r.x + r.width / 2, r.y + r.height / 2));
        })
        .map((el) => el.title || el.getAttribute('aria-label') || el.textContent),
    );
    assert.deepEqual(blocked, [], 'Covered controls: ' + blocked.join(', '));
  };
  const expected = ['compare', 'ocr', 'region', 'search', 'ai', 'notes', 'tts', 'display', 'toc'];
  const bars = async () => {
    assert((await header.isVisible()) && (await footer.isVisible()));
    await ensureHit(page.locator('.anx-pdf-toolbar button, .anx-pdf-footer :is(input,button)'));
    assert(await header.evaluate((el) => el.scrollWidth <= el.clientWidth + 1));
    assert(await footer.evaluate((el) => el.scrollWidth <= el.clientWidth + 1));
    const visible = await header.locator('[data-pdf-tool]').evaluateAll((els) => els.map(el => el.dataset.pdfTool));
    assert.deepEqual(visible, expected);
    assert.deepEqual(await header.locator('.anx-pdf-actions > button').evaluateAll(els => els.map(el => el.title)),
      ['并排阅读', '识别与校正', '框选批注', '书内搜索', '书内 AI 对话', '笔记与想法', '朗读', '阅读设置', '目录与书签', '更多阅读操作']);
    assert(await header.locator('button').evaluateAll((els) => els.every(el => el.offsetWidth >= 44 && el.offsetHeight >= 44)));
    assert.deepEqual(await footer.locator('.anx-pdf-zoom button').evaluateAll(els => els.map(el => el.title)),
      ['缩小', '恢复原始比例', '放大', '适宽', '适页']);
    assert.equal(await header.locator('button').last().getAttribute('title'), '更多阅读操作');
  };
  const geometry = () =>
    frame.evaluate((el) => [
      el.scrollLeft,
      el.scrollTop,
      ...Array.from(el.querySelectorAll('[data-pdf-page]'), (p) => {
        const { x, y, width, height } = p.getBoundingClientRect();
        return [p.dataset.pdfPage, x, y, width, height];
      }),
    ]);
  async function toggle(hidden) {
    const { x, y, width, height } = await frame.boundingBox();
    if (hidden) {
      await page.mouse.move(x + width / 2, y + height / 2);
      if (await header.isVisible()) await page.keyboard.press('Escape');
      await header.waitFor({ state: 'hidden' });
      const body = await page.evaluate(([x, y, width, height]) => [.65, .5, .35]
        .flatMap(row => [.7, .5, .6, .4].map(col => ({ x: x + width * col, y: y + height * row })))
        .find(({x, y}) => !document.elementFromPoint(x, y)?.closest('button,a')), [x, y, width, height]);
      assert(body, 'a non-interactive point is available on the paper');
      await page.touchscreen.tap(body.x, body.y);
    } else {
      // A scrolled or zoomed page may place a live PDF link at the top.
      const tapX = await page.evaluate(([x, y, width]) => [0.5, 0.8, 0.2]
        .map(ratio => x + width * ratio)
        .find(cx => !document.elementFromPoint(cx, y + 6)?.closest('button,a')), [x, y, width]);
      assert(tapX, 'a non-interactive top edge is available');
      await page.touchscreen.tap(tapX, y + 6);
    }
    await header.waitFor({ state: hidden ? 'hidden' : 'visible' });
    await footer.waitFor({ state: hidden ? 'hidden' : 'visible' });
    await delay(100);
  }
  async function stationary(label) {
    await delay(180);
    const before = await geometry();
    await toggle(true);
    assert.deepEqual(await geometry(), before, label + ' hiding bars moved content');
    await toggle(false);
    assert.deepEqual(await geometry(), before, label + ' showing bars moved content');
    await bars();
    console.log('PASS', label, JSON.stringify(before));
  }
  const rightArrow = page.locator('.anx-pdf-book > .reader-page-arrow[data-side="right"]');
  const leftArrow = page.locator('.anx-pdf-book > .reader-page-arrow[data-side="left"]');

  async function checkArrow() {
    const edge = await rightArrow.boundingBox();
    assert(edge && edge.width > 0);
    await page.mouse.move(edge.x + edge.width / 2, edge.y + edge.height / 2);
    await rightArrow.locator('svg').waitFor();
    assert.deepEqual(await rightArrow.evaluate((strip) => {
      const css = getComputedStyle(strip);
      return [css.backgroundColor, css.boxShadow, getComputedStyle(strip.querySelector('svg')).filter];
    }), ['rgba(0, 0, 0, 0)', 'none', 'none'], 'PDF margin stays transparent');
    return edge;
  }
  async function checkWidthEdges(next) {
    await frame.evaluate((el) => { el.scrollTop = 90; });
    await toggle(true);
    await rightArrow.waitFor();
    const view = await frame.boundingBox();
    const arrow = await rightArrow.boundingBox();
    const last = await page.locator('[data-pdf-slot]').last().boundingBox();
    const edge = view.x + await frame.evaluate(el => el.clientWidth);
    const space = edge - last.x - last.width;
    assert(Math.abs(arrow.width - space) <= 1, 'the entire outside margin is clickable');
    const scrolled = await frame.evaluate(el => el.scrollTop);
    if (scrolled) {
      await page.mouse.move(edge - 2, view.height * .55);
      await page.mouse.wheel(0, 100);
      await page.waitForFunction(top => document.querySelector('[data-pdf-viewport]').scrollTop > top, scrolled);
      assert.equal(await go.inputValue(), '1', 'a wheel over the margin still scrolls tall pages');
    }
    if (scrolled || next === 3) {
      await frame.evaluate((el) => { el.scrollTop = el.scrollHeight - el.clientHeight - 60; });
      await page.mouse.move(last.x + last.width / 2, view.height * .6);
      for (const wait of [80, 200, 80]) {
        await page.mouse.wheel(0, 100);
        await delay(wait);
        assert.equal(await go.inputValue(), '1', 'a wheel must not leave the bottom of the current group');
      }
    }
    await page.mouse.click(edge - space - 3, view.height * .6);
    assert.equal(await go.inputValue(), '1', 'paper does not turn');
    await page.touchscreen.tap(edge - space * .75, view.height * .32);
    await pageNumber(next);
    await leftArrow.tap();
    await pageNumber(1);
    await pinPdfToolbar(page);
    console.log('PASS fit-width side margin, 1 →', next, '→ 1');
  }
  await page.goto(origin + '/read/pdf');
  await pageNumber(1);
  await pinPdfToolbar(page);
  assert.equal(await page.locator('.reader-toolbar-handle').count(), 0);
  await page.keyboard.press('Escape');
  await header.waitFor({ state: 'hidden' });
  await page.mouse.move(72, 4);
  await header.waitFor();
  await page.keyboard.press('Tab');
  await title('缩小').focus();
  await page.mouse.move(240, 450);
  await delay(550);
  assert(await header.isVisible(), 'keyboard focus locks the toolbar');
  await page.keyboard.press('Escape');
  await header.waitFor({ state: 'hidden' });
  await page.locator('.reader-keyboard-tools').focus();
  await header.waitFor();
  await page.keyboard.press('Tab');
  assert(await header.evaluate(el => el.contains(document.activeElement)), 'keyboard entry leads into toolbar');
  await pinPdfToolbar(page);
  await firstLink.click();
  await pageNumber(2);
  await pdfTool(page, '书内后退');
  await pageNumber(1);
  for (const [width, height] of [
    [320, 520],
    [390, 844],
    [778, 375],
    [1360, 820],
  ]) {
    await page.setViewportSize({ width, height });
    await stationary('single ' + width + 'x' + height);
    await ensureHit(firstLink);
    const edge = await checkArrow();
    await page.touchscreen.tap(width / 2, height / 2);
    assert(await rightArrow.locator('svg').isHidden(), 'a touch on the body also clears a stationary cursor');
    await page.mouse.move(width / 2, height / 2);
    await checkArrow();
    await page.touchscreen.tap(edge.x + edge.width / 2, height / 2);
    await pageNumber(2);
    assert(await rightArrow.locator('svg').isHidden(), 'a tap clears mouse hover, even on a hybrid display');
    await leftArrow.tap();
    await pageNumber(1);
    await delay(150);
    const before = await geometry();
    await toggle(true);
    // A real disconnect pauses the entire cloud library. A missing write
    // acknowledgement keeps the reader open and shows the warning in place.
    await page.evaluate(async () => (await import('/src/api/readingOutbox.ts')).storageWarning());
    await warning.waitFor({ state: 'attached' });
    assert(await warning.isHidden());
    assert.equal(await page.locator('dialog[open]').count(), 0);
    await toggle(false);
    await bars();
    assert.deepEqual(await geometry(), before);
    await snap('warning-' + width);
    await warning.click();
    await page.getByRole('dialog', { name: '同步详情' }).waitFor();
    await page.keyboard.press('Escape');
    assert.deepEqual(await geometry(), before);
    await pdfTool(page, '朗读');
    const speech = page.locator('[data-speech-bar="pdf"]');
    await speech.waitFor();
    await pdfTool(page, '书内搜索');
    const close = button('关闭 PDF 面板');
    const input = page.getByLabel('书内关键词');
    await input.waitFor();
    await ensureHit(close);
    await ensureHit(input);
    await input.fill('needle');
    await input.press('PageDown');
    assert.equal(await go.inputValue(), '1');
    const aside = page.locator('aside.anx-pdf-panel');
    if (width <= 720) {
      assert(await frame.evaluate((el) => !!el.closest('[inert]')));
      assert(await speech.isHidden());
    } else {
      await bars();
      const bounds = await aside.boundingBox();
      const tts = await speech.boundingBox();
      assert(tts.x + tts.width <= bounds.x + 1);
    }
    await snap('search-' + width);
    await close.click();
    await title('关闭朗读').click();
    await speech.waitFor({ state: 'hidden' });
    await pdfTool(page, '目录与书签');
    await ensureHit(close);
    await page.getByText('Second', { exact: true }).click();
    await pageNumber(2);
    if (width > 720) await close.click();
    await aside.waitFor({ state: 'hidden' });
    await title('上一页').click();
    await pageNumber(1);
    await page.waitForFunction(() => document.querySelector('[aria-label=跳转页码]').value === '1');
    await go.fill('2');
    await go.press('Enter');
    await pageNumber(2);
    await title('上一页').click();
    await pageNumber(1);
    await title('下一页').click();
    await pageNumber(2);
    await title('上一页').click();
    await pageNumber(1);
    console.log('PASS warning, sync dialog, speech, search, contents, page input and arrows', width);
  }
  await page.setViewportSize({ width: 390, height: 844 });
  await delay(200);
  await title('下一页').click();
  const line = page.locator('[data-pdf-offset]').filter({ hasText: 'first needle near top' });
  await line.waitFor();
  await delay(100);
  await line.hover();
  assert.equal(await line.evaluate(el => getComputedStyle(el).backgroundColor), 'rgba(0, 0, 0, 0)');
  await line.click();
  assert.equal(await title('写想法').count(), 0);
  await line.dblclick();
  assert.equal(await title('写想法').count(), 0);
  await page.evaluate(() => getSelection().removeAllRanges());
  const textBox = await line.boundingBox();
  if (engine === 'chromium') {
    const session = await page.context().newCDPSession(page);
    await session.send('Input.dispatchTouchEvent', {
      type: 'touchStart', touchPoints: [{ x: textBox.x + textBox.width / 2, y: textBox.y + textBox.height / 2 }],
    });
    await delay(600);
    await session.send('Input.dispatchTouchEvent', { type: 'touchEnd', touchPoints: [] });
    await session.detach();
    await title('写想法').waitFor();
    assert((await page.evaluate(() => getSelection().toString())).trim());
    await page.keyboard.press('Escape');
    await title('写想法').waitFor({ state: 'hidden' });
  }
  await page.mouse.move(textBox.x + 1, textBox.y + textBox.height / 2);
  await page.mouse.down();
  await page.mouse.move(textBox.x + textBox.width - 1, textBox.y + textBox.height / 2, { steps: 10 });
  await page.mouse.up();
  await title('写想法').waitFor();
  await ensureHit(title('写想法'));
  assert((await page.evaluate(() => getSelection().toString())).includes('needle'));
  await snap('selection');
  const menu = page.locator('[data-pdf-selection]');
  const names = group => menu.getByRole('group', { name: group }).locator('button').evaluateAll(els => els.map(el => el.title));
  assert.deepEqual(await names('首行操作'), ['复制', '写想法', '翻译', '解释', '问 AI', '标记', '更多']);
  assert.deepEqual(await names('选文范围'), ['选词', '整句', '整段', '加上段', '撤销']);
  await title('关闭选文菜单').click();
  const breeze = page.locator('[data-pdf-offset]').filter({ hasText: 'Shore breeze.' });
  const selectAt = async (start, end) => breeze.evaluate((el, [start, end]) => {
    const range = document.createRange();
    range.setStart(el.firstChild, start);
    range.setEnd(el.firstChild, end);
    getSelection().removeAllRanges();
    getSelection().addRange(range);
    el.dispatchEvent(new MouseEvent('mouseup', { bubbles: true }));
  }, [start, end]);
  await selectAt(7, 9);
  const selected = async expected => {
    const plain = value => value.replace(/\s+/gu, '');
    assert.equal(plain(await page.evaluate(() => getSelection().toString())), plain(expected));
    assert.equal(plain(await menu.locator('[dir=auto]').first().textContent()), plain(expected));
  };
  await title('选词').waitFor();
  await selected('re');
  await title('选词').click();
  await selected('breeze');
  await title('整句').click();
  await selected('Shore breeze.');
  await title('整段').click();
  await selected('Shore breeze. Calm sea. Still calm.');
  await title('加上段').click();
  await selected('first needle near top Shore breeze. Calm sea. Still calm.');
  await snap('selection-expanded');
  await title('撤销').click();
  await selected('Shore breeze. Calm sea. Still calm.');
  await title('更多').click();
  assert.deepEqual(await names('更多操作'), ['网页搜索', '摘录卡', '暂存为出处', '标记样式', '从选中处朗读']);
  await snap('selection-more');
  await title('暂存为出处').click();
  await pinPdfToolbar(page);
  const staged = page.getByText(/已暂存选文/);
  await staged.waitFor();
  await ensureHit(staged);
  await staged.click();
  await selectAt(15, 17);
  await title('整句').click();
  await selected('Calm sea.');
  await title('更多').click();
  await title('从选中处朗读').click();
  await page.waitForFunction(() => window.spoken.at(-1) === 'Calm sea.');
  await menu.waitFor({ state: 'hidden' });
  await title('关闭朗读').click();
  await selectAt(7, 9);
  await title('选词').click();
  await title('问 AI').click();
  await page.getByPlaceholder('想问这段话的什么问题？').waitFor();
  await page.locator('aside').getByText('breeze', { exact: true }).waitFor();
  await snap('adjusted-quote');
  await button('关闭书内 AI 对话').click();
  await pinPdfToolbar(page);
  await title('上一页').click();
  await pageNumber(1);
  console.log('PASS native drag, word/sentence/paragraph/previous/undo, adjusted AI quote, correct read-aloud sentence');
  const position = await geometry();
  await region.click();
  const layer = page.getByTestId('pdf-region-layer-1');
  await layer.waitFor();
  await delay(100);
  assert.deepEqual(await geometry(), position);
  await footer.getByText('取消框选').click();
  assert.deepEqual(await geometry(), position);
  await region.click();
  await layer.waitFor();
  const box = await layer.boundingBox();
  await page.mouse.move(box.x + 50, box.y + 120);
  await page.mouse.down();
  await page.mouse.move(box.x + 240, box.y + 240, { steps: 10 });
  await page.mouse.up();
  const draft = page.getByRole('dialog', { name: '保存 PDF 区域批注' });
  await draft.waitFor();
  assert(await frame.evaluate((el) => !!el.closest('[inert]')));
  await draft.locator('textarea').fill('合成框选');
  await button('稍后继续').click();
  const resume = page.getByText(/继续框选草稿/);
  await resume.waitFor();
  await ensureHit(resume);
  await bars();
  assert.deepEqual(await geometry(), position);
  await snap('region-draft');
  await resume.click();
  assert.equal(await draft.locator('textarea').inputValue(), '合成框选');
  page.once('dialog', (d) => d.accept());
  await button('丢弃草稿').click();
  await draft.waitFor({ state: 'hidden' });
  await pdfTool(page, '阅读设置');
  await snap('settings-mobile');
  const rotation = title('顺时针旋转 90°');
  await ensureHit(rotation);
  for (const degrees of [90, 180, 270, 0]) {
    await rotation.click();
    await page.waitForFunction(degrees => {
      const current = document.querySelector('[data-pdf-tool="rotate"]');
      const paper = document.querySelector('[data-pdf-page="1"]');
      return current?.textContent.endsWith('当前 ' + degrees + '°') &&
        Number(paper?.querySelector('.anx-pdf-text-layer')?.dataset.mainRotation ?? 0) === degrees &&
        (paper.clientWidth > paper.clientHeight) === (degrees % 180 === 90);
    }, degrees);
  }
  console.log('PASS mobile PDF settings rotate the paper and text layer in sync through all four orientations');
  await button('重排本页文字').click();
  await ensureHit(button('返回原页'));
  await button('返回原页').click();
  await pageNumber(1);
  console.log('PASS region overlay coordinates, cancel, draft form, resume and reflow');
  await page.setViewportSize({ width: 1360, height: 820 });
  await delay(220);
  await checkWidthEdges(2);
  await pdfTool(page, '适页');
  await stationary('fit page');
  await title('恢复原始比例').click();
  assert.equal(await title('恢复原始比例').textContent(), '100%');
  await title('放大').click();
  assert.equal(await title('恢复原始比例').textContent(), '110%');
  await title('缩小').click();
  assert.equal(await title('恢复原始比例').textContent(), '100%');
  await page.keyboard.press('-');
  assert.equal(await title('恢复原始比例').textContent(), '90%');
  await page.keyboard.press('=');
  assert.equal(await title('恢复原始比例').textContent(), '100%');
  await title('适页').click();
  await delay(200);
  assert.equal(await title('适页').getAttribute('aria-pressed'), 'true');
  assert.equal(await title('适宽').getAttribute('aria-pressed'), 'false');
  await rightArrow.waitFor();
  const arrow = await rightArrow.boundingBox();
  const paper = await page.locator('[data-pdf-slot="1"]').boundingBox();
  assert(arrow.x >= paper.x + paper.width);
  assert(Math.abs(arrow.x - (paper.x + paper.width)) < 1);
  await page.mouse.click(paper.x + paper.width - 3, arrow.height * .5);
  assert.equal(await go.inputValue(), '1', 'paper should not turn');
  for (const fraction of [.35, .7]) {
    const y = arrow.height * fraction;
    await page.mouse.move(arrow.x + 8, y);
    const icon = await rightArrow.locator('svg').boundingBox();
    assert(icon && Math.abs(icon.y + icon.height / 2 - y) < 2, 'PDF arrow follows vertical position');
  }
  await page.mouse.click(arrow.x + arrow.width - 3, arrow.height * .74);
  await pageNumber(2);
  await leftArrow.tap();
  await pageNumber(1);
  await pinPdfToolbar(page);
  await title('更多阅读操作').click();
  await button('添加书签').click();
  await page.getByText('已添加书签', { exact: true }).waitFor();
  assert.equal(bookmarks.length, 1);
  await pdfTool(page, '目录与书签');
  await button('页面缩略图').click();
  await page.waitForFunction(() => document.querySelector('aside canvas')?.height > 160);
  await snap('thumbnails');
  await button('第 2 页').click();
  await pageNumber(2);
  await button('书签').click();
  const mark = page.locator('aside button').filter({ hasText: '第 1 页' });
  assert.equal(await mark.count(), 1);
  await snap('bookmarks');
  await mark.click();
  await pageNumber(1);
  await button('关闭 PDF 面板').click();
  await pinPdfToolbar(page);
  await title('更多阅读操作').click();
  const removing = page.waitForResponse(r => r.request().method() === 'DELETE' && r.url().endsWith('/api/notes/mark'));
  await button('移除书签').click();
  await page.getByText('已移除书签', { exact: true }).waitFor();
  await removing;
  assert.equal(bookmarks.length, 0);
  await page.mouse.move(paper.x + paper.width / 2, paper.y + paper.height / 2);
  await page.mouse.wheel(0, 100);
  await pageNumber(2);
  await page.mouse.wheel(0, -100);
  await pageNumber(1);
  console.log('PASS PDF fit-page wheel moves one page');
  await pinPdfToolbar(page);
  await snap('fit-page-arrows');
  console.log('PASS full-height page strips, protected paper and bookmark add/remove');

  // Paint synthetic scan pixels into this test canvas. Sampling a compositor
  // screenshot checks the actual filter, while getImageData verifies that the
  // backing pixels used to identify the original remain untouched.
  const canvas = page.locator('[data-pdf-page="1"] canvas');
  const paint = async (label, expected) => {
    const original = [[255, 255, 255], [0, 0, 0], [128, 128, 128], [225, 32, 100], [97, 181, 65], [36, 125, 254]];
    await canvas.evaluate((el, colors) => {
      const ctx = el.getContext('2d');
      colors.forEach((value, i) => {
        ctx.fillStyle = 'rgb(' + value.join(',') + ')';
        ctx.fillRect(0, i * 60, 120, 60);
      });
    }, original);
    const pixels = await canvas.screenshot({ path: evidence ? resolve(evidence, label + '.png') : undefined });
    const [raw, displayed] = await canvas.evaluate(async (el, png) => {
      const image = new Image();
      image.src = 'data:image/png;base64,' + png;
      await image.decode();
      const clipped = document.createElement('canvas');
      clipped.width = image.width;
      clipped.height = image.height;
      clipped.getContext('2d').drawImage(image, 0, 0);
      return [el, clipped].map((source) => Array.from({ length: 6 }, (_, i) =>
        [...source.getContext('2d').getImageData(30, 30 + i * 60, 1, 1).data].slice(0, 3)));
    }, pixels.toString('base64'));
    assert.deepEqual(raw, original);
    assert.deepEqual(displayed.slice(3), original.slice(3));
    assert.deepEqual(displayed.slice(0, 2), expected);
    console.log('PASS', label, JSON.stringify(displayed));
  };
  await pdfTool(page, '阅读设置');
  const filter = page.locator('[data-pdf-tool="filter"]');
  const tone = async (label) => {
    await filter.selectOption({ label });
    await page.waitForFunction(value => document.querySelector('[data-pdf-tool="filter"]')?.selectedOptions[0].textContent === value, label);
  };
  for (const [mode, pattern] of [['护眼', /sepia/], ['深色', /invert/], ['随主题', /url/]]) {
    await tone(mode);
    assert.match(await canvas.evaluate((el) => getComputedStyle(el).filter), pattern);
  }
  await button('关闭 PDF 面板').click();
  await delay(250);
  await paint('paper-day', [[241, 245, 237], [32, 62, 50]]);
  await page.emulateMedia({ colorScheme: 'dark' });
  await page.waitForFunction(() => document.documentElement.dataset.theme === 'dark');
  await paint('paper-night', [[21, 35, 30], [220, 234, 223]]);
  await checkArrow();
  if (evidence) await page.screenshot({ path: resolve(evidence, 'arrow-night.png') });
  await pdfTool(page, '阅读设置');
  await tone('原色');
  await button('关闭 PDF 面板').click();
  await delay(250);
  await paint('paper-original', [[255, 255, 255], [0, 0, 0]]);
  await page.emulateMedia({ colorScheme: 'light' });
  // A checkbox backed by a server mutation can have a transient controlled
  // render before its new value arrives. Wait for the actual saved value.
  const option = async (name, checked) => {
    await page.getByLabel(name).click();
    await page.waitForFunction(({ name, checked }) => [...document.querySelectorAll('label')]
      .some((label) => label.innerText.includes(name) && label.querySelector('input')?.checked === checked),
      { name, checked });
  };
  await pdfTool(page, '阅读设置');
  await option('双页从右向左阅读', true);
  await button('关闭 PDF 面板').click();
  await leftArrow.click();
  await pageNumber(2);
  await page.keyboard.press('ArrowRight');
  await pageNumber(1);
  await pdfTool(page, '阅读设置');
  await option('双页从右向左阅读', false);
  await option('双页时封面单独显示', false);
  await button('关闭 PDF 面板').click();
  const layout = async value => {
    await pdfTool(page, '阅读设置');
    await page.locator('[data-pdf-tool="layout"]').selectOption(value);
    await page.waitForFunction(next => document.querySelector('[data-pdf-tool="layout"]')?.value === next, value);
    await button('关闭 PDF 面板').click();
  };
  await layout('double');
  await pageNumber(2);
  await stationary('spread');
  await breeze.waitFor();
  const crossing = await page.evaluate(() => {
    const run = (page, text) => [...document.querySelectorAll('[data-pdf-page="' + page + '"] [data-pdf-offset]')]
      .find(node => node.textContent.includes(text));
    const first = run(1, 'External site'), last = run(2, 'Shore breeze.');
    const range = document.createRange();
    range.setStart(first.firstChild, 1);
    range.setEnd(last.firstChild, 5);
    getSelection().removeAllRanges();
    getSelection().addRange(range);
    last.dispatchEvent(new MouseEvent('mouseup', { bubbles: true }));
    return getSelection().toString().trim();
  });
  await title('选词').click();
  await selected('External');
  await title('撤销').click();
  await selected(crossing);
  await title('加上段').click();
  await selected('Internal destination External site first needle near top Shore breeze. Calm sea. Still calm.');
  await title('撤销').click();
  await selected(crossing);
  await title('关闭选文菜单').click();
  console.log('PASS cross-page native selection, previous paragraph, undo and original range');
  await page.mouse.move(350, 370);
  await page.mouse.wheel(0, 100);
  await delay(200);
  assert.equal(await go.inputValue(), '1', 'wheel does not turn even a fully visible spread');
  await rightArrow.tap();
  await pageNumber(3);
  await pageNumber(4);
  assert.equal(await go.inputValue(), '3');
  await leftArrow.click();
  await pageNumber(1);
  await pageNumber(2);
  await pdfTool(page, '适宽');
  await delay(220);
  await checkWidthEdges(3);
  await layout('scroll');
  await delay(350);
  await frame.evaluate((el) => (el.scrollTop = 312));
  await stationary('continuous, scrolled');
  assert.equal(await page.locator('.anx-pdf-book > .reader-page-arrow').count(), 0);
  assert((await geometry())[1] > 0);
  await pdfTool(page, '放大');
  await page.setViewportSize({ width: 390, height: 844 });
  await delay(350);
  await frame.evaluate((el) => {
    el.scrollLeft = 80;
    el.scrollTop = 170;
  });
  await stationary('manual zoom, panned');
  assert((await geometry())[0] > 0);
  notesUnavailable = true;
  await page.reload();
  await pageNumber(1);
  await pinPdfToolbar(page);
  await title('更多阅读操作').click();
  await button('重试读取书签').waitFor();
  assert.equal(await button('添加书签').count(), 0);
  await page.keyboard.press('PageDown');
  assert.equal(await go.inputValue(), '1', 'a dialog must consume shortcuts before they turn pages');
  notesUnavailable = false;
  await button('重试读取书签').click();
  await button('添加书签').waitFor();
  await page.keyboard.press('Escape');
  await page.locator('dialog[open]').waitFor({ state: 'hidden' });
  assert(await header.isVisible());
  assert.equal(bookmarks.length, 0);
  console.log('PASS failed bookmark lookup, retry, dialog keyboard isolation and Escape');
  corrected = true;
  await page.reload();
  await pageNumber(1);
  const ocr = page.getByLabel('识别行 · abcdefg');
  await ocr.scrollIntoViewIfNeeded();
  await ocr.hover();
  assert.deepEqual(await ocr.evaluate((el) => {
    const css = getComputedStyle(el);
    return [css.backgroundColor, css.touchAction];
  }), ['rgba(0, 0, 0, 0)', 'auto']);
  await ocr.click();
  await ocr.tap();
  assert.equal(await title('写想法').count(), 0);
  const rect = await ocr.boundingBox();
  const y = rect.y + rect.height / 2;
  await page.mouse.move(rect.x + 2, y);
  await page.mouse.down();
  await page.mouse.move(rect.x + rect.width * .4, y, { steps: 10 });
  await page.mouse.up();
  await title('写想法').waitFor();
  await ensureHit(title('写想法'));
  const handles = page.getByLabel('调整识别选区终点');
  const end = await handles.boundingBox();
  assert(Math.abs(end.x + end.width / 2 - rect.x - rect.width * 3 / 7) < 1);
  await menu.getByText('识别区域 · 拖动选区边缘调整范围').waitFor();
  assert.equal(await title('整句').count(), 0);
  await snap('ocr-drag');
  await title('更多').click();
  assert.deepEqual(await names('更多操作'), ['网页搜索', '摘录卡', '暂存为出处', '标记样式']);
  await title('更多').click();
  await ensureHit(handles);
  await page.mouse.move(end.x + end.width / 2, end.y + end.height / 2);
  await page.mouse.down();
  await page.mouse.move(rect.x + rect.width * .2, y, { steps: 10 });
  await page.mouse.up();
  await menu.getByText('ab', { exact: true }).waitFor();
  await title('复制').click();
  assert.equal(await page.evaluate(() => window.fixtureClipboard), 'ab');
  await handles.waitFor({ state: 'hidden' });
  if (engine === 'chromium') {
    const session = await page.context().newCDPSession(page);
    const touch = (type, dy = 0) => session.send('Input.dispatchTouchEvent', {
      type, touchPoints: type === 'touchEnd' ? [] : [{ x: rect.x + rect.width / 2, y: y + dy }],
    });
    await touch('touchStart');
    await delay(540);
    await touch('touchEnd');
    await handles.waitFor();
    await title('写想法').waitFor();
    const handle = await handles.boundingBox();
    assert(Math.abs(handle.x + handle.width / 2 - rect.x - rect.width * 4 / 7) < 1);
    await page.keyboard.press('Escape');
    await handles.waitFor({ state: 'hidden' });
    const before = await frame.evaluate(el => el.scrollTop);
    await touch('touchStart');
    for (const dy of [-8, -24, -45, -72]) await touch('touchMove', dy);
    await touch('touchEnd');
    await session.detach();
    await delay(600);
    assert(await frame.evaluate(el => el.scrollTop) > before);
    assert.equal(await handles.count(), 0);
    assert.equal(await title('写想法').count(), 0);
  }
  console.log('PASS OCR hover, click, tap and exact drag' + (engine === 'chromium' ? ', long press and touch scroll' : ''));
  await pdfTool(page, '识别与校正');
  await button('复制本页文字').click();
  assert.equal(await page.evaluate(() => window.fixtureClipboard), 'abcdefg');
  const setup = page.getByRole('link', { name: '去配置' });
  await setup.waitFor();
  assert.match(await setup.getAttribute('href'), /section=ocr#rapidocr/);
  const settings = page.getByRole('region', { name: '识别范围和方式' });
  await settings.getByLabel('识别范围', { exact: true }).selectOption('range');
  await settings.getByLabel('指定页码').fill('1,3');
  service = 'locked';
  await page.evaluate(() => window.dispatchEvent(new Event('focus')));
  await settings.getByText(/无法解锁外部识别服务/).waitFor();
  service = 'ready';
  await settings.getByRole('button', { name: '重试', exact: true }).click();
  await setup.waitFor({ state: 'hidden' });
  await settings.getByRole('button', { name: '重试', exact: true }).waitFor({ state: 'hidden' });
  assert.equal(await settings.getByLabel('指定页码').inputValue(), '1,3');
  assert.equal(await settings.getByText(/刷新服务|文字识别设置/).count(), 0);
  assert.deepEqual(ocrWrites, []);
  console.log('PASS OCR full-page copy, configuration, foreground refresh, server lock, retry, retained range, no jobs started');
  assert.deepEqual(errors, []);
} catch (error) {
  if (page && evidence) await page.screenshot({ path: resolve(evidence, 'failed.png') });
  throw error;
} finally {
  await browser?.close();
  await dev.close();
}

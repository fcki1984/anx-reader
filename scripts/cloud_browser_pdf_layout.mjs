// Disposable browser, local Vite and a two-page synthetic PDF. No real library or service.
import assert from 'node:assert/strict';
import { mkdir } from 'node:fs/promises';
import { resolve } from 'node:path';
import { setTimeout as delay } from 'node:timers/promises';
import { createServer } from '../web_client/node_modules/vite/dist/node/index.js';
import { makePdf } from './cloud_browser_pdf_fixture.mjs';
const { chromium } = await import(process.env.PLAYWRIGHT_CORE || 'playwright-core');
const evidence = process.env.EVIDENCE;
const dev = await createServer({
  root: resolve('web_client'),
  server: { host: '127.0.0.1', port: 0, hmr: false, proxy: { '/api': { bypass: () => false } } },
  logLevel: 'error',
});
const pdf = makePdf();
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
  browser = await chromium.launch({
    executablePath: process.env.CHROME,
    args: ['--disable-gpu', '--no-sandbox'],
  });
  console.log('Chromium', browser.version());
  page = await browser.newPage({
    viewport: { width: 390, height: 844 },
    reducedMotion: 'reduce',
    hasTouch: true,
  });
  page.setDefaultTimeout(7500);
  page.on('pageerror', (e) => errors.push(e.message));
  await page.addInitScript(() => {
    window.EventSource = class extends EventTarget {
      constructor() {
        super();
        setTimeout(() => this.dispatchEvent(new Event('ready')), 5);
      }
      close() {}
    };
  });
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
    if (p === '/api/books/pdf') return route.fulfill({ json: book });
    if (p === '/api/pdf/pdf/corrections') return route.fulfill({ json: { id: 'pdf', items: [] } });
    if (p.endsWith('/progress')) return route.fulfill({ json: { ...book, ...req.postDataJSON() } });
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
  const bars = async () => {
    assert((await header.isVisible()) && (await footer.isVisible()));
    await ensureHit(page.locator('.anx-pdf-toolbar button, .anx-pdf-footer :is(input,button)'));
    assert(await header.evaluate((el) => el.scrollWidth <= el.clientWidth + 1));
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
    // The center may be the gutter of a two-page spread.
    const { x, y, width, height } = await frame.boundingBox();
    if (width <= 720) await page.touchscreen.tap(x + width / 2, y + height / 2);
    else await page.mouse.click(x + width / 2, y + height / 2);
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
  await page.goto(origin + '/read/pdf');
  await pageNumber(1);
  await firstLink.click();
  await pageNumber(2);
  await title('书内后退').click();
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
    await page.touchscreen.tap(width - 3, height / 2);
    assert.equal(await go.inputValue(), '1', 'tapping the outer margin turned a page');
    const before = await geometry();
    await toggle(true);
    await page.context().setOffline(true);
    await warning.waitFor({ state: 'attached' });
    assert(await warning.isHidden());
    assert.equal(await page.locator('dialog[open]').count(), 0);
    await toggle(false);
    await bars();
    assert.equal(await warning.evaluate((el) => el.previousElementSibling?.title), '搜索');
    assert.deepEqual(await geometry(), before);
    await snap('warning-' + width);
    await warning.click();
    await page.getByRole('dialog', { name: '同步详情' }).waitFor();
    await page.keyboard.press('Escape');
    await page.context().setOffline(false);
    await warning.waitFor({ state: 'detached' });
    assert.deepEqual(await geometry(), before);
    await title('朗读').click();
    const speech = page.locator('[data-speech-bar="pdf"]');
    await speech.waitFor();
    await title('搜索').click();
    const close = button('关闭 PDF 面板');
    const input = page.getByPlaceholder('输入页内关键词…');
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
    await title('目录').click();
    await ensureHit(close);
    await page.getByText('Second', { exact: true }).click();
    await pageNumber(2);
    if (width > 720) await close.click();
    await aside.waitFor({ state: 'hidden' });
    await title('上一页').click();
    await pageNumber(1);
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
  const textBox = await line.boundingBox();
  await page.mouse.move(textBox.x + 1, textBox.y + textBox.height / 2);
  await page.mouse.down();
  await page.mouse.move(textBox.x + textBox.width - 1, textBox.y + textBox.height / 2, { steps: 10 });
  await page.mouse.up();
  await title('写想法').waitFor();
  await ensureHit(title('写想法'));
  assert((await page.evaluate(() => getSelection().toString())).includes('needle'));
  await snap('selection');
  await title('更多').click();
  await title('暂存为出处').click();
  const staged = page.getByText(/已暂存选文/);
  await staged.waitFor();
  await ensureHit(staged);
  await staged.click();
  await title('上一页').click();
  await pageNumber(1);
  console.log('PASS native drag selection and accessible selection menu');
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
  await title('阅读设置').click();
  await button('重排本页文字').click();
  await ensureHit(button('返回原页'));
  await button('返回原页').click();
  await pageNumber(1);
  console.log('PASS region overlay coordinates, cancel, draft form, resume and reflow');
  await page.setViewportSize({ width: 1360, height: 820 });
  await title('切换适宽/适页').click();
  await stationary('fit page');
  await title('阅读设置').click();
  await page.getByLabel('双页时封面单独显示').uncheck();
  await button('关闭 PDF 面板').click();
  const layout = title('切换单页/双页/连续滚动');
  await layout.click();
  await pageNumber(2);
  await stationary('spread');
  await layout.click();
  await title('切换适宽/适页').click();
  await delay(350);
  await frame.evaluate((el) => (el.scrollTop = 312));
  await stationary('continuous, scrolled');
  assert((await geometry())[1] > 0);
  await title('放大').click();
  await page.setViewportSize({ width: 390, height: 844 });
  await delay(350);
  await frame.evaluate((el) => {
    el.scrollLeft = 80;
    el.scrollTop = 170;
  });
  await stationary('manual zoom, panned');
  assert((await geometry())[0] > 0);
  assert.deepEqual(errors, []);
} catch (error) {
  if (page && evidence) await page.screenshot({ path: resolve(evidence, 'failed.png') });
  throw error;
} finally {
  await browser?.close();
  await dev.close();
}

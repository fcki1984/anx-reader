// Only called by test/service/cloud_book_preferences_test.dart for a disposable loopback library.
import { pinPdfToolbar, pdfTool } from './cloud_browser_pdf_tools.mjs';
import { createServer } from '../web_client/node_modules/vite/dist/node/index.js';
import assert from 'node:assert/strict';
import path from 'node:path';
import { mkdtemp, rm, mkdir } from 'node:fs/promises';
import { tmpdir } from 'node:os';
import { setTimeout as delay } from 'node:timers/promises';
const { chromium } = await import(process.env.PLAYWRIGHT_CORE || 'playwright-core');
const port = Number(process.env.ANX_SYNTHETIC_PORT);
assert(Number.isInteger(port) && port > 0 && port < 65536);
const keys = JSON.parse(process.env.ANX_SYNTHETIC_BOOKS);
assert.equal(keys.length, 7);
const host = '127.0.0.1';
const dir = await mkdtemp(path.join(tmpdir(), 'prefs-web-'));
const out = process.env.EVIDENCE || dir;
await mkdir(out, { recursive: true });
let dev, browser, page;
try {
  dev = await createServer({
    root: path.resolve('web_client'),
    cacheDir: path.join(dir, 'vite'),
    logLevel: 'error',
    server: {
      host,
      port: 0,
      watch: null,
      hmr: false,
      proxy: { '/api': { target: 'http://' + host + ':' + port } },
    },
  });
  await dev.listen();
  const url = dev.resolvedUrls.local[0];
  browser = await chromium.launch({
    executablePath: process.env.CHROME,
    args: ['--disable-gpu', '--no-sandbox', '--host-resolver-rules=MAP * ~NOTFOUND, EXCLUDE 127.0.0.1'],
  });
  console.log('Chromium', browser.version());
  page = await browser.newPage({ viewport: { width: 390, height: 844 }, locale: 'zh-CN' });
  page.setDefaultTimeout(15000);
  const errors = [],
    sends = [],
    writes = [];
  page.on('pageerror', (e) => errors.push(e.message));
  page.on('request', (r) => {
    const dest = new URL(r.url()).pathname;
    if (r.method() === 'POST' && dest === '/api/translate') sends.push(r.postDataJSON());
    if (r.method() === 'PATCH' && dest.endsWith('/preferences')) writes.push(r.postDataJSON());
  });
  page.on('response', (r) => {
    if (r.status() >= 400 && !r.url().includes('/auth/me'))
      console.log('HTTP', r.status(), new URL(r.url()).pathname);
  });
  const snap = async (name) => page.screenshot({ path: path.join(out, name + '.png') });
  const goto = async (i) => page.goto(url + 'read/' + encodeURIComponent(keys[i]));
  const button = (name) => page.getByRole('button', { name, exact: true });
  const test = (label) => page.getByTestId(label);
  const patch = async (action, route = '/preferences?sha=') => {
    const [res] = await Promise.all([
      page.waitForResponse((r) => r.request().method() === 'PATCH' && r.url().includes(route)),
      action(),
    ]);
    const data = await res.json();
    assert.equal(res.status(), 200, JSON.stringify(data));
    await delay(120);
    return data.values;
  };
  await page.goto(url);
  await page.locator('input[type=password]').fill(process.env.ANX_SYNTHETIC_PW);
  await page.locator('button[type=submit]').click();
  await page.waitForSelector('input[type=file]', { state: 'attached' });
  for (let i = 0; i < 3; i++) {
    await goto(i);
    await page.waitForFunction(
      () => !!document.querySelector('iframe')?.contentWindow.reader?.view?.lastLocation?.cfi,
    );
    await test('epub-translate-btn').click();
    const mode = ['parallel', 'sentence', 'translation-only'][i];
    await test('epub-translate-mode-' + mode)
      .getByText('本书偏好')
      .waitFor();
    await test('translation-destination').waitFor();
    assert.match(await test('translation-destination').innerText(), /自定义 HTTP.*de/);
    assert.equal(await page.getByLabel('窄屏上下对照').isChecked(), i === 0);
    assert.equal(await page.getByLabel('本书下次打开时').inputValue(), 'manual');
    await snap('epub-' + mode);
  }
  await goto(3);
  await pinPdfToolbar(page);
  await page.locator('[data-pdf-page="1"] canvas').waitFor();
  assert.equal(await page.getByTitle('切换单页/双页/连续滚动').innerText(), '双页');
  // At phone widths the filter label collapses to an icon. Confirm the
  // chosen mode as well as the actual filter on the rendered page.
  assert.equal(await page.getByTitle('切换护眼/深色滤镜').textContent(), '护眼');
  assert.match(
    await page.locator('[data-pdf-page="1"] canvas').evaluate((c) => getComputedStyle(c).filter),
    /sepia\(0\.28\)/,
  );
  await pdfTool(page, '阅读设置');
  await page.getByText('从右向左', { exact: false }).first().waitFor();
  await snap('pdf');
  await button('关闭 PDF 面板').click();
  await button('关闭 PDF 面板').waitFor({ state: 'hidden' });
  assert.deepEqual(writes, []);
  const pdf = await patch(() => pdfTool(page, '顺时针旋转 90°'));
  assert.equal(pdf.rotationQuarterTurns, 2);
  assert.equal(pdf.columnOrder, 'rightFirst');
  for (let i = 4; i < 7; i++) {
    await goto(i);
    await page.getByTitle('漫画阅读设置').click();
    assert.equal(
      await test('comic-mode-' + ['rtl', 'webtoon', 'ltr'][i - 4]).getAttribute('aria-pressed'),
      'true',
    );
    assert.equal(await page.getByLabel('裁去纯白页边').isChecked(), i === 4);
    assert.equal(await page.getByLabel('画面宽度', { exact: false }).inputValue(), String(70 + i));
    if (i !== 5)
      assert.equal(
        await test(i === 4 ? 'comic-mode-double' : 'comic-split-btn').getAttribute('aria-pressed'),
        'true',
      );
    await snap('comic-' + i);
    if (i === 4)
      assert.deepEqual(await patch(() => test('comic-mode-ltr').click()), {
        mode: 'ltr',
        layout: 'pair',
        trim: true,
        width: 74,
      });
    if (i === 5) assert.equal(await patch(() => button('恢复书库默认设置').click()), null);
  }
  assert.equal(writes.length, 3);
  assert.deepEqual(sends, []);
  console.log(
    'PASS 3 EPUB layouts, PDF view and 3 CBZ layouts applied. Only explicit edits written. Zero translation requests on open.',
  );
  await goto(0);
  await page.waitForFunction(
    () => !!document.querySelector('iframe')?.contentWindow.reader?.view?.lastLocation?.cfi,
  );
  await test('epub-translate-btn').click();
  await test('translation-destination').waitFor();
  // This controlled input reflects the acknowledged book preference.
  // uncheck() asserts immediately, before the PATCH can finish.
  const stacked = page.getByLabel('窄屏上下对照');
  assert.equal(await stacked.isChecked(), true);
  assert.deepEqual(await patch(() => stacked.click()), {
    mode: 'parallel',
    stacked: false,
  });
  await page.waitForFunction(() => {
    const checkbox = [...document.querySelectorAll('label')]
      .find(label => label.textContent.includes('窄屏上下对照'))?.querySelector('input');
    return checkbox?.checked === false;
  });
  assert.equal(sends.length, 0);
  await test('epub-translate-btn').click();
  async function select(accept) {
    await page.evaluate(() => {
      const w = document.querySelector('iframe').contentWindow;
      const view = w.reader.view;
      const { doc, index } = view.renderer.getContents()[0];
      const range = doc.createRange();
      const p = doc.querySelector('p').firstChild;
      range.setStart(p, 2);
      range.setEnd(p, 9);
      w.flutter_inappwebview.callHandler('onSelectionEnd', {
        text: range.toString(),
        cfi: view.getCFI(index, range),
        left: 0.15,
        bottom: 0.45,
      });
    });
    let checked = false;
    page.once('dialog', async (d) => {
      assert.match(d.message(), /Google 网页.*自定义 HTTP.*fr/);
      checked = true;
      if (accept) await d.accept();
      else await d.dismiss();
    });
    await test('epub-sel-translate-btn').click();
    await page.getByText(accept ? 'Translated' : '已取消，未发送原文。', { exact: true }).waitFor();
    assert(checked);
    await button('关闭结果').click();
  }
  await select(false);
  assert.equal(sends.length, 0);
  await select(true);
  assert.equal(sends[0].targetLang, 'fr');
  await test('epub-translate-btn').click();
  await test('translation-destination').waitFor();
  await page.setViewportSize({ width: 1152, height: 770 });
  await patch(() => test('epub-translate-mode-parallel').click());
  await page.waitForFunction(
    () =>
      !!document
        .querySelector('iframe')
        ?.contentWindow.reader?.view?.shadowRoot?.querySelector('#anx-parallel'),
  );
  await page.waitForFunction(() =>
    document
      .querySelector('iframe')
      ?.contentWindow.reader?.view?.shadowRoot?.querySelector('#anx-parallel')
      ?.innerText.includes('Translated'),
  );
  assert(sends.some((r) => r.targetLang === 'de'));
  assert(sends.every((r) => r.scope));
  console.log(
    'PASS native service mismatch prompts before selection sends. Selection fr, full text de, actual service remains custom.',
  );
  await page.goto(url + 'settings');
  await button('翻译').click();
  const language = page.getByLabel('选文目标语言', { exact: true });
  await language.scrollIntoViewIfNeeded();
  await page.getByText(/云库保留了旧版服务列表.*实际翻译使用/).waitFor();
  assert.equal(await language.inputValue(), 'fr');
  assert.equal(await page.getByLabel('全文目标语言', { exact: true }).inputValue(), 'de');
  await snap('translation-settings');
  const values = await patch(() => language.selectOption('ja'), '/preferences/translation');
  assert.equal(values.translateTo, 'ja');
  assert.equal(values.translateService, 'googleWeb');
  assert.deepEqual(errors, []);
  console.log('PASS separate shared language controls and original native services preserved.');
} catch (error) {
  if (page) {
    console.error((await page.locator('body').innerText()).slice(0, 1700));
    await page.screenshot({ path: path.join(out, 'failure.png') }).catch(() => {});
  }
  throw error;
} finally {
  await browser?.close();
  await dev?.close();
  await rm(dir, { recursive: true, force: true });
}

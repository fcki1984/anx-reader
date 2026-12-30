// Uses the same temporary loopback Anx Cloud library as shared_display_test.dart.
import { createServer } from '../web_client/node_modules/vite/dist/node/index.js';
import assert from 'node:assert/strict';
import { mkdir } from 'node:fs/promises';
import { resolve } from 'node:path';
import { comic } from './cloud_browser_reader_fixture.mjs';

const port = Number(process.env.ANX_SYNTHETIC_PORT);
const password = process.env.ANX_SYNTHETIC_PASSWORD;
assert(Number.isInteger(port) && port > 0 && port <= 65535 && password);
const driver = await import(process.env.PLAYWRIGHT || 'playwright-core');
const webkit = process.env.ENGINE === 'webkit';
const dev = await createServer({
  root: resolve('../web_client'),
  logLevel: 'error',
  server: {
    host: '127.0.0.1',
    port: 0,
    hmr: false,
    watch: null,
    proxy: { '/api': { target: 'http://127.0.0.1:' + port } },
  },
});
const out = process.env.EVIDENCE;
const errors = [];
let browser, page;
try {
  if (out) await mkdir(out, { recursive: true });
  await dev.listen();
  const origin = 'http://127.0.0.1:' + dev.httpServer.address().port;
  const engine = (driver.default ?? driver)[webkit ? 'webkit' : 'chromium'];
  browser = await engine.launch({
    executablePath: process.env.CHROME,
    args: webkit ? [] : ['--disable-gpu', '--no-sandbox'],
  });
  const fresh = async (width) => {
    await page?.close();
    page = await browser.newPage({ viewport: { width, height: 800 } });
    page.setDefaultTimeout(11000);
    page.on('pageerror', (e) => errors.push(e.message));
    page.on('response', (r) => {
      if (r.status() >= 400) errors.push(r.status() + ' ' + new URL(r.url()).pathname);
    });
    const response = await page.request.post(origin + '/api/auth/login', {
      headers: { Origin: origin, 'X-Anx-Client': 'web' },
      data: { password, mode: 'web' },
    });
    assert.equal(response.status(), 200);
  };
  const pick = () => page.getByLabel('漫画自动翻页间隔');
  const save = async (path, edit) => {
    const result = page.waitForResponse(
      (r) => r.request().method() === 'PATCH' && new URL(r.url()).pathname === path,
    );
    await edit();
    const response = await result;
    assert.equal(response.status(), 200, path);
    return response.json();
  };
  const intervals = async (label = '本书') => {
    await page.getByTitle('漫画阅读设置', { exact: true }).click();
    await pick().waitFor();
    assert(
      await page.locator('header').evaluate((el) => el.scrollWidth <= el.clientWidth + 1),
      label + ' toolbar overflow',
    );
  };
  await fresh(1280);
  await page.goto(origin + '/settings?section=comic');
  await pick().waitFor();
  const key = await page.evaluate(
    async (bytes) => {
      const { api } = await import('/src/api/client.ts');
      return (await api.importBookFile(new File([new Uint8Array(bytes)], 'timer.cbz'))).bookKey;
    },
    [...comic()],
  );
  const book = origin + '/read/' + encodeURIComponent(key);
  const perBook = '/api/books/' + encodeURIComponent(key) + '/preferences';
  assert.equal(
    (await save('/api/preferences/comicPdf', () => pick().selectOption('15'))).values.comicAutoFlipSeconds,
    15,
  );
  await page.goto(book);
  await intervals();
  assert.equal(await pick().inputValue(), '15');
  await pick().selectOption('custom');
  const custom = page.getByLabel('自定义翻页秒数');
  await custom.fill('4');
  await custom.blur();
  await page.getByText('未保存，请输入 5–3600 之间的整数。').waitFor();
  await custom.fill('');
  await custom.pressSequentially('12');
  assert.equal((await save(perBook, () => custom.press('Enter'))).values.comicAutoFlipSeconds, 12);
  await page.getByTitle('关闭', { exact: true }).click();
  await page.getByTitle('开始自动翻页', { exact: true }).click();
  await page.getByTitle('停止自动翻页', { exact: true }).waitFor();
  await fresh(320);
  await page.goto(book);
  await page.getByTitle('开始自动翻页', { exact: true }).waitFor();
  await intervals();
  assert.equal(await pick().inputValue(), 'custom');
  assert.equal(await page.getByLabel('自定义翻页秒数').inputValue(), '12');
  assert(await page.locator('aside').evaluate((el) => el.scrollWidth <= el.clientWidth + 1));
  if (out) await page.screenshot({ path: resolve(out, 'comic-320.png') });
  await save(perBook, () => page.getByText('恢复书库默认设置', { exact: true }).click());
  await page.reload();
  await intervals();
  assert.equal(await pick().inputValue(), '15');
  assert.deepEqual(errors, []);
  console.log(
    'PASS real Anx Cloud · default 15, manual start at 12, fresh 320px browser at 12 paused, reset to 15',
  );
} catch (error) {
  if (page && out) await page.screenshot({ path: resolve(out, 'comic-pref-failure.png') }).catch(() => {});
  if (page)
    console.error(
      (
        await page
          .locator('body')
          .innerText()
          .catch(() => '')
      ).slice(0, 600),
      errors,
    );
  throw error;
} finally {
  await browser?.close();
  await dev.close();
}

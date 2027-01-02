// Synthetic page, intercepted HTTP and no service credentials. Run from the repository root.
import { createServer } from '../web_client/node_modules/vite/dist/node/index.js';
import { createMockState } from './cloud_browser_mock_state.mjs';
import assert from 'node:assert/strict';
import { mkdir } from 'node:fs/promises';
import { resolve } from 'node:path';

const driver = await import(process.env.PLAYWRIGHT_CORE || 'playwright-core');
const engine = process.env.ENGINE === 'webkit' ? 'webkit' : 'chromium';
const out = process.env.EVIDENCE;
const dev = await createServer({
  root: resolve('web_client'),
  logLevel: 'error',
  server: { host: '127.0.0.1', port: 0, hmr: false, watch: null, proxy: { '/api': { bypass: () => false } } },
});
const book = {
  title: '渡口',
  format: 'cbz',
  bookKey: 'comic',
  filePath: 'synthetic.cbz',
  fileSha256: 'v1',
  hasFile: true,
  lastReadPosition: '',
  readingPercentage: 0,
  progressUpdateTimeIso: new Date(0).toISOString(),
};
const svg = `<svg xmlns="http://www.w3.org/2000/svg" width="800" height="1000">
  <rect width="800" height="1000" fill="#cee4e6"/>
  <circle cx="380" cy="454" r="127" fill="#f3b171"/>
  <path d="M0 640L190 490L310 586L580 394L800 592V1000H0Z" fill="#588695"/>
  <path d="M0 600L235 679L600 545L800 567V1000H0Z" fill="#2c5a66"/>
  <path d="M0 656H800V1000H0Z" fill="#1e4053"/>
  <path d="M100 763H520M0 695H195M540 815H785M388 705H705" stroke="#719eab" stroke-width="8"/>
  <path d="M173 692H495L448 745H220Z" fill="#ce7857" stroke="#14283b" stroke-width="8"/>
  <path d="M338 468V689H190Z" fill="#fff5df" stroke="#14283b" stroke-width="8"/>
  <g stroke="#192a35" stroke-width="6" fill="#fffdf8">
    <path d="M40 77Q40 30 88 30H335Q382 30 382 77V222Q382 270 335 270H282L245 335L235 270H88Q40 270 40 222Z"/>
    <path d="M425 178Q425 124 471 124H708Q762 124 762 178V326Q762 376 708 376H568L510 430L521 376H471Q425 376 425 326Z"/>
  </g>
  <g font-size="32" fill="#152b34" text-anchor="middle" font-family="sans-serif">
    <text x="210" y="106">Can you see it?</text>
    <text x="595" y="197">The last ferry!</text>
    <text x="400" y="963" fill="#fff">We made it before nightfall.</text>
  </g>
</svg>`;
const originals = [];
let fail = true,
  strip = false;
const version = book.fileSha256;
const errors = [];
let browser;
try {
  if (out) await mkdir(out, { recursive: true });
  await dev.listen();
  const origin = 'http://127.0.0.1:' + dev.httpServer.address().port;
  browser = await (driver.default ?? driver)[engine].launch({
    executablePath: process.env.CHROME,
    args: engine === 'webkit' ? [] : ['--disable-gpu', '--no-sandbox'],
  });
  console.log(engine, browser.version());
  const page = await browser.newPage({
    viewport: { width: 1240, height: 900 },
    hasTouch: true,
    reducedMotion: 'reduce',
  });
  page.setDefaultTimeout(10000);
  page.on('pageerror', (e) => errors.push(e.message));
  await page.addInitScript(() => {
    window.EventSource = class extends EventTarget {
      close() {}
    };
  });
  const state = createMockState();
  await page.route('**/*', (route) => {
    const request = route.request();
    const url = new URL(request.url());
    const p = url.pathname;
    if (url.origin !== origin) {
      errors.push(url.origin);
      return route.abort();
    }
    if (!p.startsWith('/api/')) return route.continue();
    const reply = (json) => route.fulfill({ json });
    if (p === '/api/auth/me') return reply({ deviceId: 'test', libraryId: 'test', generation: '1' });
    if (p === '/api/web/state') return state(route);
    if (p === '/api/books/comic') return reply(book);
    if (p === '/api/cabinets') return reply({ revision: 1, cabinets: [] });
    if (p === '/api/books/comic/preferences')
      return reply({ verified: true, values: strip ? { mode: 'strip', trim: true } : {} });
    if (p === '/api/comics/comic/manifest') return reply({ pageCount: 1, etag: `"cbz-manifest-${version}"` });
    if (p === '/api/comics/comic/page/0') {
      if (url.searchParams.get('variant') === 'original') {
        originals.push(url.searchParams.get('v'));
        if (fail) {
          fail = false;
          return route.fulfill({ status: 503, body: '' });
        }
      }
      if (strip)
        return route.fulfill({
          contentType: 'image/svg+xml',
          body:
            '<svg xmlns="http://www.w3.org/2000/svg" width="320" height="2000">' +
            '<rect width="320" height="2000" fill="#fff"/><rect x="26" y="23" width="250" height="1950" fill="#215465"/></svg>',
        });
      const size = url.searchParams.get('variant') === 'original' ? 4 : 0.5;
      return route.fulfill({
        contentType: 'image/svg+xml',
        body: svg.replace(
          'width="800" height="1000"',
          `width="${size * 800}" height="${size * 1000}" viewBox="0 0 800 1000"`,
        ),
      });
    }
    if (/^\/api\/(comics|ai|translate)\//.test(p)) errors.push(p);
    if (p.endsWith('/opened')) return reply({ lastReadAtIso: new Date().toISOString() });
    if (p.endsWith('/reading-time')) return reply({ ok: true, seq: 1, totalReadingSeconds: 1 });
    if (p.endsWith('/progress')) return reply({ ...book, ...request.postDataJSON() });
    return reply({ turns: [], entries: [], items: [], values: {}, conflicts: [], payload: {} });
  });
  const button = (name) => page.getByRole('button', { name, exact: true });
  const click = (name) => button(name).click();
  const title = (name) => page.getByTitle(name, { exact: true });
  const snap = async (name) => out && page.screenshot({ path: resolve(out, engine + '-' + name + '.png') });
  const lens = page.locator('[data-comic-lens]');
  const scan = page.locator('[data-comic-page="1"] img');
  const viewport = page.getByTestId('comic-viewport');
  const original = page.locator('[data-comic-original]');
  const settle = () =>
    page.evaluate(() => new Promise((resolve) => requestAnimationFrame(() => requestAnimationFrame(resolve))));
  async function checkPoint(x, y, factor) {
    await settle();
    const tile = await scan.boundingBox(),
      glass = await lens.boundingBox(),
      image = await lens.locator('img').boundingBox();
    for (const [axis, extent, point] of [
      ['x', 'width', x],
      ['y', 'height', y],
    ]) {
      const center = glass[axis] + glass[extent] / 2;
      assert(Math.abs(center - point) < 2, JSON.stringify({ point, axis, glass }));
      assert(Math.abs(image[extent] - tile[extent] * factor) < 2, JSON.stringify({ image, tile }));
      assert(Math.abs((center - image[axis]) / factor - (point - tile[axis])) < 2, 'wrong original point ' + axis);
    }
  }
  await page.goto(origin + '/read/comic');
  await scan.waitFor();
  await settle();
  assert.deepEqual(originals, []);
  assert.equal(await title('漫画翻译').count(), 0);
  assert.equal(await title('高清原图').count(), 0);
  await click('放大镜');
  await click('重试加载原图');
  await page.waitForFunction(() => document.querySelector('[data-comic-lens] img')?.naturalWidth === 3200);
  assert.deepEqual(originals, ['v1', 'v1']);
  const box = await scan.boundingBox();
  const x = Math.round(box.x + box.width * 0.41),
    y = Math.round(box.y + box.height * 0.69);
  await page.mouse.move(x, y);
  await checkPoint(x, y, 2.5);
  await snap('lens-desktop');
  await click('3×');
  await checkPoint(x, y, 3);
  await page.keyboard.press('ArrowRight');
  await checkPoint(x + 13, y, 3);
  await page.getByLabel('镜面直径').press('End');
  assert.equal((await lens.boundingBox()).width, 182);
  await click('查看整张原图');
  await page.getByText('3200 × 4000 像素').waitFor();
  await settle();
  const fit = await original.boundingBox(),
    root = await viewport.boundingBox();
  assert(Math.abs(fit.height - root.height) <= 1);
  assert(Math.abs(fit.width - fit.height * 0.8) <= 1);
  await click('原始尺寸');
  assert.equal((await original.boundingBox()).width, 3200);
  await click('适宽');
  assert.equal((await original.boundingBox()).width, await original.evaluate((el) => el.parentElement.clientWidth));
  await click('返回放大镜');
  await checkPoint(x + 13, y, 3);
  await page.keyboard.press('Escape');
  await lens.waitFor({ state: 'detached' });
  await click('缩放');
  await title('放大').click();
  assert.equal(await title('恢复原始大小').innerText(), '125% · 还原');
  await click('放大镜');
  await settle();
  const art = await viewport.boundingBox();
  await page.mouse.move(Math.round(art.width * 0.58), Math.round(art.y + art.height * 0.48));
  await checkPoint(Math.round(art.width * 0.58), Math.round(art.y + art.height * 0.48), 3);
  await click('缩放');
  await title('恢复原始大小').click();
  await click('旋转');
  for (let turn = 1; turn <= 3; turn++) {
    await click('顺时针旋转 90°');
    await title('关闭').click();
    await click('放大镜');
    await settle();
    const b = await scan.boundingBox();
    const px = Math.round(b.x + b.width * 0.38),
      py = Math.round(b.y + b.height * 0.36);
    await page.mouse.move(px, py);
    await checkPoint(px, py, 3);
    assert.match(await lens.locator('img').evaluate((i) => i.style.transform), new RegExp(turn * 90 + 'deg'));
    await click('旋转');
  }
  await click('恢复原图方向');
  await title('关闭').click();
  await page.setViewportSize({ width: 320, height: 780 });
  await click('放大镜');
  await settle();
  await click('2×');
  await page.getByLabel('镜面直径').press('Home');
  await settle();
  assert.equal((await lens.boundingBox()).width, 100);
  const mobile = await scan.boundingBox();
  const tapY = Math.round(mobile.y + mobile.height * 0.47);
  await page.touchscreen.tap(137, tapY);
  await checkPoint(137, tapY, 2);
  if (engine === 'chromium') {
    const session = await page.context().newCDPSession(page);
    for (const [type, x] of [
      ['touchStart', 137],
      ['touchMove', 210],
      ['touchEnd', null],
    ]) {
      await session.send('Input.dispatchTouchEvent', { type, touchPoints: x ? [{ x, y: tapY }] : [] });
    }
    await checkPoint(210, tapY, 2);
    await session.detach();
  }
  await snap('lens-mobile');
  for (const element of [page.locator('header'), page.locator('footer'), page.getByLabel('放大镜工具')]) {
    assert(await element.evaluate((el) => el.scrollWidth <= el.clientWidth + 1));
  }
  assert.equal(await page.getByLabel('漫画页码进度条').inputValue(), '1');
  await page.goBack();
  await lens.waitFor({ state: 'detached' });
  assert.equal(new URL(page.url()).pathname, '/read/comic');
  await click('漫画阅读设置');
  await click('放入书柜');
  const dialog = page.getByRole('dialog', { name: '放入书柜' });
  await dialog.getByText(/还没有漫画书柜/).waitFor();
  await dialog.getByLabel('关闭').click();
  await title('关闭').click();
  strip = true;
  await page.reload();
  await scan.waitFor();
  await page.waitForFunction(() => document.querySelector('[data-comic-page] img').getBoundingClientRect().left < -15);
  await viewport.evaluate((el) => {
    el.scrollTop = el.scrollHeight - el.clientHeight;
  });
  await page.getByText(/1 \/ 1 · 100%/).waitFor();
  const end = await viewport.evaluate((el) => el.scrollTop);
  await click('放大镜');
  await settle();
  const r = await viewport.boundingBox();
  await page.mouse.move(110, Math.round(r.y + r.height * 0.62));
  await checkPoint(110, Math.round(r.y + r.height * 0.62), 2.5);
  assert.match(await title('跳转到页码').innerText(), /100%/);
  assert(Math.abs((await viewport.evaluate((el) => el.scrollTop)) - end) < 1);
  await viewport.evaluate((el) => {
    el.scrollTop -= 320;
  });
  await settle();
  assert(!/100%/.test(await title('跳转到页码').innerText()));
  assert(originals.every((v) => v === version));
  assert.deepEqual(errors, []);
  console.log(
    'PASS full-resolution lens, retry, keyboard, touch, zoom, 4 rotations, size, full image, back, cabinet and trimmed strip ending',
  );
} finally {
  await browser?.close();
  await dev.close();
}

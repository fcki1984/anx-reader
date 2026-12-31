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
const bubbles = [
  {
    source: 'Can you see it?',
    text: '看到了吗？',
    box: [0.08, 0.055, 0.445, 0.243],
    sourceBox: [0.11, 0.069, 0.42, 0.115],
  },
  {
    source: 'The last ferry!',
    text: '最后一班渡船！',
    box: [0.56, 0.145, 0.92, 0.35],
    sourceBox: [0.59, 0.156, 0.9, 0.208],
  },
  {
    source: 'We made it before nightfall.',
    text: '我们赶在天黑前到了。',
    box: [0.12, 0.847, 0.88, 0.99],
    sourceBox: [0.19, 0.926, 0.81, 0.975],
  },
  { text: '没有足够空间时，仍能在对照中完整读到这句话。', box: [0.64, 0.48, 0.71, 0.51] },
  { text: '没有定位的译文也会保留。' },
  { text: '位置重复时不覆盖原有译文。', box: [0.08, 0.055, 0.445, 0.243] },
];
const calls = [];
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
  const page = await browser.newPage({ viewport: { width: 1240, height: 900 }, reducedMotion: 'reduce' });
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
    if (p === '/api/books/comic/preferences') return reply({ verified: true, values: {} });
    if (p === '/api/comics/comic/manifest') return reply({ pageCount: 1 });
    if (p === '/api/comics/comic/page/0') return route.fulfill({ contentType: 'image/svg+xml', body: svg });
    if (p === '/api/comics/translation') return reply({ label: '合成视觉模型', scope: 'test' });
    if (p === '/api/comics/comic/translate/0') {
      calls.push(request.postDataJSON());
      if (calls.length === 1) return reply({ bubbles });
      // A crop starting away from the top and left of the original scan.
      const relative = (box) => box.map((n, i) => (n - (i % 2 ? 0.1 : 0.5)) * 2);
      return reply({
        bubbles: [
          { ...bubbles[1], box: relative(bubbles[1].box), sourceBox: relative(bubbles[1].sourceBox) },
        ],
      });
    }
    if (p.endsWith('/opened')) return reply({ lastReadAtIso: new Date().toISOString() });
    if (p.endsWith('/reading-time')) return reply({ ok: true, seq: 1, totalReadingSeconds: 1 });
    if (p.endsWith('/progress')) return reply({ ...book, ...request.postDataJSON() });
    return reply({ turns: [], entries: [], items: [], values: {}, conflicts: [], payload: {} });
  });
  const button = (name) => page.getByRole('button', { name, exact: true });
  const preview = page.locator('[data-comic-translation]');
  const check = async (name, expected = bubbles.slice(0, 3)) => {
    await page.evaluate(
      () => new Promise((resolve) => requestAnimationFrame(() => requestAnimationFrame(resolve))),
    );
    const labels = await preview.evaluate((node) => {
      const area = node.getBoundingClientRect();
      return [...node.querySelectorAll('[data-bubble]')]
        .filter((el) => getComputedStyle(el).visibility === 'visible')
        .map((el) => {
          const css = getComputedStyle(el),
            r = el.getBoundingClientRect();
          return {
            text: el.textContent,
            font: parseFloat(css.fontSize),
            stroke: parseFloat(css.webkitTextStrokeWidth),
            background: css.backgroundColor,
            border: css.borderTopWidth,
            overflow: el.scrollWidth > el.clientWidth,
            box: [
              (r.left - area.left) / area.width,
              (r.top - area.top) / area.height,
              (r.right - area.left) / area.width,
              (r.bottom - area.top) / area.height,
            ],
          };
        });
    });
    if (out) await page.screenshot({ path: resolve(out, name + '.png') });
    console.log(name, JSON.stringify(labels));
    assert.deepEqual(
      labels.map((l) => l.text),
      expected.map((b) => b.text),
    );
    labels.forEach(({ box, font, stroke, background, border, overflow }, i) => {
      const [l, t, r, b] = expected[i].box;
      const [x, y, x2, y2] = expected[i].sourceBox;
      assert(box[0] >= l && box[1] >= t && box[2] <= r && box[3] <= b);
      assert(box[0] > x2 || box[1] > y2 || box[2] < x || box[3] < y);
      assert(font >= 12 && stroke > 0 && !overflow);
      assert.equal(background, 'rgba(0, 0, 0, 0)');
      assert.equal(border, '0px');
    });
  };
  await page.goto(origin + '/read/comic');
  await page.getByTitle('漫画翻译').click();
  await preview.waitFor();
  const src = await preview.locator('img').getAttribute('src');
  assert.equal(calls.length, 0);
  await button('确认发送整页并翻译').click();
  const transcript = page.locator('ol[aria-label="原文与译文"]');
  await transcript.waitFor();
  assert.deepEqual(
    await transcript.locator('li p:last-child').allTextContents(),
    bubbles.map((b) => b.text),
  );
  await check('01-full');
  assert.deepEqual(calls[0].box, [0, 0, 800, 1000]);
  await page.setViewportSize({ width: 390, height: 844 });
  await check('02-narrow');
  await button('查看原图').click();
  assert.equal(await preview.locator('[data-bubble]').count(), 0);
  assert.equal(await preview.locator('img').getAttribute('src'), src);
  await button('查看译文').click();
  await page.setViewportSize({ width: 1240, height: 900 });
  await button('适宽').click();
  await check('03-wide');
  assert.equal(calls.length, 1);
  await button('适页').click();
  await button('重新选择范围').click();
  await button('手动框选').click();
  const rect = await preview.boundingBox();
  await page.mouse.move(rect.x + rect.width - 0.5, rect.y + rect.height * 0.6);
  await page.mouse.down();
  await page.mouse.move(rect.x + rect.width / 2, rect.y + rect.height * 0.1, { steps: 10 });
  await page.mouse.up();
  await button('确认发送选区并翻译').click();
  await transcript.waitFor();
  assert.equal(calls.length, 2);
  assert(calls[1].box.every((v, i) => Math.abs(v - [400, 100, 800, 600][i]) <= 2));
  await check('04-crop', [bubbles[1]]);
  assert.deepEqual(errors, []);
  console.log(
    'PASS transparent labels, source clearance, complete transcript, resize, original and selected region',
  );
} finally {
  await browser?.close();
  await dev.close();
}

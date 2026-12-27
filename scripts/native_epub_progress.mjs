// Run the exact native WebView observer against the packaged reader entry point.
// Playwright fulfills every request from local assets or the synthetic EPUB.
import assert from 'node:assert/strict';
import { readFile } from 'node:fs/promises';
import { setTimeout as delay } from 'node:timers/promises';
import { epub } from './cloud_browser_epub_fixture.mjs';

const pw = await import(process.env.PLAYWRIGHT || 'playwright-core');
const { chromium } = pw.default ?? pw;
const source = await readFile('lib/utils/js/epub_progress.dart', 'utf8');
const observer = source.split("r'''")[1].split("'''")[0];
const origin = 'http://127.0.0.1:31003';
const errors = [];
const bundle = process.argv.includes('--bundle');
const style = {
  fontSize: 1,
  spacing: 1.6,
  fontWeight: 400,
  fontName: 'system',
  letterSpacing: 0,
  textIndent: 0,
  paragraphSpacing: 1,
  fontColor: '#111111',
  backgroundColor: '#ffffff',
  topMargin: 20,
  bottomMargin: 20,
  sideMargin: 5,
  maxColumnCount: 2,
  columnThreshold: 500,
  writingMode: 'horizontal-tb',
  pageTurnStyle: 'noAnimation',
  reduceMotion: true,
  useBookStyles: false,
  codeHighlightTheme: 'off',
  backgroundImage: '',
};
const browser = await chromium.launch({
  executablePath: process.env.CHROME,
  args: ['--disable-gpu', '--no-sandbox', '--disable-background-networking'],
});
async function open(width, height, initialCfi = '') {
  const page = await browser.newPage({
    viewport: { width, height },
    ...(bundle && { userAgent: 'Mozilla/5.0 Chrome/99.0.4844.51' }),
  });
  page.setDefaultTimeout(7500);
  page.on('pageerror', (e) => errors.push(e.message));
  page.on('console', (m) => {
    if (m.type() === 'error') console.error(m.text());
  });
  await page.route('**/*', async (route) => {
    const url = new URL(route.request().url());
    if (url.origin !== origin) return route.abort();
    if (url.pathname === '/sample.epub')
      return route.fulfill({ body: epub, contentType: 'application/epub+zip' });
    if (!url.pathname.startsWith('/foliate-js/')) return route.abort();
    return route.fulfill({ path: 'assets' + url.pathname });
  });
  await page.addInitScript(() => {
    window.events = [];
    window.flutter_inappwebview = {
      callHandler: (name, data) => {
        window.events.push({ name, data });
        return Promise.resolve(null);
      },
    };
  });
  const params = new URLSearchParams(
    Object.entries({
      url: origin + '/sample.epub',
      initialCfi,
      style,
      importing: false,
      readingRules: { convertChineseMode: 'none', bionicReadingMode: false },
    }).map(([k, v]) => [k, JSON.stringify(v)]),
  );
  await page.goto(origin + '/foliate-js/index.html?' + params);
  await page.waitForFunction(() => events.some((e) => e.name === 'onLoadEnd'));
  assert(
    await page.evaluate(
      (bundle) =>
        [...document.scripts].some((s) => s.src.endsWith(bundle ? '/dist/bundle.js' : '/src/book.js')),
      bundle,
    ),
  );
  await page.evaluate(observer);
  await delay(350);
  return page;
}
const current = (page) =>
  page.evaluate(() => {
    const { cfi, fraction } = reader.view.lastLocation;
    return { cfi, percentage: fraction };
  });
const moves = (page) =>
  page.evaluate(() =>
    events
      .filter((e) => e.name === 'onReadingPosition')
      .map(({ data: { cfi, percentage } }) => ({ cfi, percentage })),
  );
const last = async (page) => (await moves(page)).at(-1);
async function turn(page) {
  const before = await current(page);
  await page.evaluate(() => nextPage());
  await page.waitForFunction((cfi) => reader.view.lastLocation.cfi !== cfi, before.cfi);
  assert.deepEqual(await last(page), await current(page));
}
try {
  console.log('Chromium', browser.version(), bundle ? 'dist/bundle.js' : 'src/book.js');
  const a = await open(1080, 758);
  await turn(a);
  await turn(a);
  const original = await last(a);
  await a.close();
  const b = await open(395, 720, original.cfi);
  const small = await current(b);
  assert.notEqual(small.cfi, original.cfi);
  console.log({ original, small });
  await b.setViewportSize({ width: 840, height: 619 });
  await b.evaluate(() => changeStyle({ fontSize: 1.6 }));
  await delay(530);
  assert.notEqual((await current(b)).cfi, small.cfi);
  assert.deepEqual(await moves(b), []);
  console.log('PASS cross-screen restore, window and font resize leave original progress alone');
  await turn(b);
  const saved = await last(b);
  await b.setViewportSize({ width: 600, height: 648 });
  await delay(460);
  assert.deepEqual(await last(b), saved);
  await b.evaluate(() => goToHref('b.xhtml'));
  assert.match((await last(b)).cfi, /^epubcfi\(\/6\/4/);
  await b.evaluate((cfi) => goToCfi(cfi), original.cfi);
  assert.equal((await last(b)).cfi, original.cfi);
  await b.evaluate(() => back());
  await b.waitForFunction(() => reader.view.lastLocation.cfi.startsWith('epubcfi(/6/4'));
  assert.match((await last(b)).cfi, /^epubcfi\(\/6\/4/);
  await b.evaluate(() => forward());
  await b.waitForFunction(() => reader.view.lastLocation.cfi.startsWith('epubcfi(/6/2'));
  assert.equal((await last(b)).cfi, original.cfi);
  console.log('PASS turn, reflow, chapter link, bookmark, history back and forward');
  await b.evaluate(() => nextPage());
  assert.notDeepEqual(await last(b), original);
  await b.evaluate((loc) => anxContinueAt(loc.cfi, loc.percentage), original);
  assert.deepEqual(await last(b), original);
  assert(await b.evaluate(() => goToPercent(0.75, 1)));
  assert.deepEqual(await last(b), await current(b));
  const n = (await moves(b)).length;
  assert.equal(await b.evaluate((loc) => goToCfiVerified(loc, 'absent'), original.cfi), null);
  assert.equal((await moves(b)).length, n);
  const match = await b.evaluate(() => {
    const { doc, index } = reader.view.renderer.getContents()[0];
    const r = doc.createRange(),
      text = doc.querySelector('p').firstChild;
    r.setStart(text, 135);
    r.setEnd(text, 161);
    return goToCfiVerified(reader.view.getCFI(index, r), r.toString());
  });
  assert.equal(match.resolved, true);
  assert.equal((await moves(b)).length, n);
  console.log(
    'PASS exact restore/undo, slider, verified search result and failed cross-chapter lookup without intermediate saves',
  );
  await b.evaluate(() => changeStyle({ pageTurnStyle: 'scroll' }));
  await delay(610);
  assert.equal((await moves(b)).length, n);
  const beforeScroll = await current(b);
  await b.evaluate(() => {
    window.scrollEvents = [];
    const el = reader.view.renderer;
    el.addEventListener('relocate', (e) => scrollEvents.push(e.detail.reason));
    for (const doc of [document, el.getContents()[0]?.doc]) {
      doc.addEventListener('wheel', () => scrollEvents.push('wheel:' + el.getAttribute('flow')), true);
    }
  });
  await b.mouse.move(240, 304);
  await b.mouse.wheel(0, 420);
  await delay(900);
  console.log({ beforeScroll, after: await current(b), events: await b.evaluate(() => scrollEvents) });
  assert((await moves(b)).length > n);
  assert.deepEqual(await last(b), await current(b));
  await b.evaluate(() => setReadingFocus(true, {}));
  await b.locator('#anx-reading-focus [data-action=sentence]').click();
  const beforeFocus = await last(b);
  await b.locator('#anx-reading-focus [data-action=next]').click();
  await delay(400);
  assert.notEqual((await last(b)).cfi, beforeFocus.cfi);
  assert.deepEqual(await last(b), await current(b));
  console.log('PASS scroll mode alone, actual wheel input and focus next sentence');
  await b.evaluate(() => setReadingFocus(false));
  await b.evaluate(() => changeStyle({ pageTurnStyle: 'noAnimation' }));
  await delay(550);
  const position = await current(b);
  await b.evaluate(() => ttsHere());
  const utterances = await b.evaluate(() => ttsCollectDetails(95, true));
  const later = utterances.at(-1);
  assert(later?.cfi);
  const beforeNarration = (await moves(b)).length;
  await b.evaluate(() => ttsCollectDetails(50, true));
  assert.equal((await moves(b)).length, beforeNarration);
  await b.evaluate((cfi) => ttsHighlightByCfi(cfi), later.cfi);
  await delay(360);
  assert.notEqual((await current(b)).cfi, position.cfi);
  assert.equal((await last(b)).cfi, later.cfi);
  console.log('PASS narration prefetch stays passive, following a later line records its CFI');
  await b.close();
  assert.deepEqual(errors, []);
} finally {
  await browser.close();
}

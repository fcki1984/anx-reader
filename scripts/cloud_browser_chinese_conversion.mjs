// Run from the repository root. Read only packaged local assets and an in-memory EPUB.
// FROZEN_READER_ROOT can point at a 2.0.17 checkout for a second, independent run.
import assert from 'node:assert/strict';
import { createHash } from 'node:crypto';
import { readFile } from 'node:fs/promises';
import { join, resolve } from 'node:path';
import { makeEpub } from './cloud_browser_epub_fixture.mjs';

const engine = process.env.ENGINE === 'webkit' ? 'webkit' : 'chromium';
const pw = await import(process.env.PLAYWRIGHT || 'playwright-core');
const origin = 'http://127.0.0.1:31003';
const prefix = '😀 EPUB · ';
const suffix = ' / END';
const sample = '标记汉字书页 / 標記漢字書頁';
const epub = makeEpub('Other', '<p id="sample">' + prefix + sample + suffix + '</p>');
const style = {
  fontSize: 1.4,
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
  maxColumnCount: 1,
  columnThreshold: 500,
  writingMode: 'horizontal-tb',
  pageTurnStyle: 'noAnimation',
  reduceMotion: true,
  useBookStyles: false,
  codeHighlightTheme: 'off',
  backgroundImage: '',
};
const params = new URLSearchParams(
  Object.entries({
    url: origin + '/sample.epub',
    initialCfi: '',
    style,
    importing: false,
    readingRules: { convertChineseMode: 'none', bionicReadingMode: false },
  }).map(([key, value]) => [key, JSON.stringify(value)]),
);
const browser = await pw[engine].launch({
  executablePath: process.env.CHROME,
  args: engine === 'webkit' ? [] : ['--disable-gpu', '--no-sandbox', '--disable-background-networking'],
});
async function check(root, entry) {
  const page = await browser.newPage({
    viewport: { width: 720, height: 740 },
    userAgent: entry === 'bundle' ? 'Mozilla/5.0 Chrome/99.0.0.0' : 'Mozilla/5.0 Chrome/138.0.0.0',
  });
  const errors = [];
  if (process.env.CONVERSION_DEBUG) {
    page.on('console', (m) => console.log(entry, m.type(), m.text().slice(0, 200)));
    page.on('pageerror', (err) => console.log('error', err.message));
    page.on('requestfailed', (r) => console.log('failed', r.url().split('?')[0], r.failure()));
  }
  page.on('pageerror', (err) => errors.push(err.message));
  await page.route('**/*', async (route) => {
    const req = route.request(),
      u = new URL(req.url());
    if (req.method() === 'GET' && u.origin === origin) {
      if (u.protocol === 'blob:') return route.continue();
      if (u.pathname === '/sample.epub')
        return route.fulfill({ body: epub, contentType: 'application/epub+zip' });
      if (u.pathname === '/reader-frame.html' && entry === 'web')
        return route.fulfill({ path: 'web_client/public/reader-frame.html' });
      if (u.pathname.startsWith('/foliate-js/'))
        return route.fulfill({ path: join(root, 'assets', u.pathname) });
    }
    errors.push(req.method() + ' ' + u.origin + u.pathname);
    return route.abort();
  });
  await page.addInitScript(() => {
    window.events = [];
    window.addEventListener('message', (e) => {
      if (e.data?.__anxFoliate) window.events.push(e.data.name);
    });
    window.flutter_inappwebview = {
      callHandler: async (name) => {
        window.events.push(name);
        return null;
      },
    };
  });
  await page.goto(origin + (entry === 'web' ? '/reader-frame.html?' : '/foliate-js/index.html?') + params);
  await page
    .waitForFunction(() => events.includes('onLoadEnd') && reader.view.lastLocation?.cfi, null, {
      timeout: 12000,
    })
    .catch(async (error) => {
      console.error(
        entry,
        errors,
        await page.evaluate(() => [window.events, document.title, window.reader?.view?.lastLocation?.cfi]),
      );
      throw error;
    });
  const script = entry === 'bundle' ? '/dist/bundle.js' : '/src/book.js';
  assert(await page.evaluate((path) => [...document.scripts].some((s) => s.src.endsWith(path)), script));
  const result = await page.evaluate(
    async ({ prefix, sample, suffix, web }) => {
      const view = reader.view;
      const { doc, index } = view.renderer.getContents()[0];
      const current = () => doc.querySelector('#sample').firstChild;
      const identify = () => {
        const range = doc.createRange();
        range.setStart(current(), prefix.length);
        range.setEnd(current(), prefix.length + sample.length);
        return view.getCFI(index, range);
      };
      const cfi = identify();
      const rows = [];
      for (const mode of ['none', 's2t', 't2s', 'none']) {
        const rules = { convertChineseMode: mode };
        if (web) await window.__anxReadingFeatures(rules, cfi);
        else window.readingFeatures(rules);
        await new Promise((resolve) => requestAnimationFrame(() => requestAnimationFrame(resolve)));
        const range = view.resolveCFI(cfi).anchor(doc);
        rows.push({
          mode,
          text: range.toString(),
          originalCfi: identify() === cfi,
          sameContext: current().data === prefix + range.toString() + suffix,
        });
      }
      return { cfi, rows, progress: events.filter((name) => name === 'onReadingPosition').length };
    },
    { prefix, sample, suffix, web: entry === 'web' },
  );
  // The frozen reader translates individual mapped characters only. Keep the
  // two unsupported variants in the sample to show the actual coverage.
  assert.deepEqual(
    result.rows.map((r) => r.text),
    [sample, '标記漢字書頁 / 標記漢字書頁', '标记汉字书页 / 標记汉字书页', sample],
  );
  assert(result.rows.every((row) => row.originalCfi && row.sameContext));
  assert.equal(result.progress, 0);
  assert.deepEqual(errors, []);
  console.log(
    'PASS',
    entry,
    script,
    result.cfi,
    JSON.stringify(result.rows.map((r) => r.text)),
    'no external traffic',
  );
  await page.close();
}
try {
  console.log(engine, browser.version());
  const targets = [['2.1', process.cwd()]];
  if (process.env.FROZEN_READER_ROOT) targets.push(['2.0.17', resolve(process.env.FROZEN_READER_ROOT)]);
  for (const [name, root] of targets) {
    const source = await readFile(join(root, 'assets/foliate-js/src/book.js'), 'utf8');
    const code = source.slice(
      source.indexOf('const convertChineseHandler'),
      source.indexOf('const bionicReadingHandler'),
    );
    const tables = [...code.matchAll(/const zh_[st] = '([^']+)'/g)].map((m) => m[1]);
    const bundle = await readFile(join(root, 'assets/foliate-js/dist/bundle.js'), 'utf8');
    assert.equal(tables.length, 2);
    assert(tables.every((table) => bundle.includes(table)));
    console.log(
      name,
      'character table sizes',
      tables.map((t) => t.length),
      'function SHA256',
      createHash('sha256').update(code).digest('hex'),
    );
    for (const entry of name === '2.1' ? ['web', 'native', 'bundle'] : ['native', 'bundle'])
      await check(root, entry);
  }
} finally {
  await browser.close();
}

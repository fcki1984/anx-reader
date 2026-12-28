// Synthetic interactive EPUB in a private, disposable browser profile.
// No network other than the Vite loopback server and intercepted mock API.
import { makeEpub } from './cloud_browser_epub_fixture.mjs';
import { execFileSync } from 'node:child_process';
import assert from 'node:assert/strict';
import { mkdtemp, rm } from 'node:fs/promises';
import { tmpdir } from 'node:os';
import { resolve } from 'node:path';
import { setTimeout as delay } from 'node:timers/promises';
import { createServer } from '../web_client/node_modules/vite/dist/node/index.js';

const markup = [
  '<h1 id="title">翻页与互动练习</h1>',
  '<p id="quote">海面上出现了一条银色的弧线，船驶向港口。</p>',
  '<p><button id="check">查看答案</button></p>',
  '<p id="answer" hidden="hidden">东边</p>',
  '<p><button id="again" onclick="document.getElementById(&quot;out&quot;).textContent=&quot;已重试&quot;">重试</button></p>',
  '<p id="out">等待互动</p><p id="state">静态页</p>',
  '<p><button id="hint">显示提示</button></p><p id="hints" style="display: none">提示内容</p>',
  '<p><input type="text" id="word" value="" /><button id="verify">核对</button></p>',
  '<output id="result">未答题</output>',
  '<p><input type="checkbox" id="option" /><label for="option">第二问</label><span id="feedback">未选择</span></p>',
  '<details id="more"><summary>提示</summary><p>从哪边出发？</p></details>',
  '<script src="exercise.js" type="text/javascript"></script>',
  '<script type="text/javascript">document.addEventListener("DOMContentLoaded", function () {document.getElementById("out").textContent="准备好了"});</script>',
  '<p>阅读练习，与其他书页相同。</p>'.repeat(70),
].join('');
const epub = execFileSync(
  'python3',
  [
    '-c',
    String.raw`
from zipfile import ZipFile, ZIP_DEFLATED
import io,sys
buf=io.BytesIO()
with ZipFile(io.BytesIO(sys.stdin.buffer.read())) as orig, ZipFile(buf,'w',compression=ZIP_DEFLATED) as z:
 for name in orig.namelist():
  content=orig.read(name)
  if name=='content.opf': content=content.replace(b'</manifest>',b'<item id="exercise" href="exercise.js" media-type="text/javascript"/></manifest>')
  z.writestr(name,content)
 z.writestr("exercise.js","""
  window.addEventListener('load', function() {
    document.getElementById('state').textContent = '习题已载入';
    document.getElementById('check').addEventListener('click', function () {
      const answer = document.getElementById('answer');
      answer.hidden = !answer.hidden;
      this.textContent = answer.hidden ? '查看答案' : '隐藏答案';
    });
    document.getElementById('hint').onclick = () => {
      const hint = document.getElementById('hints');
      hint.style.display = hint.style.display === 'none' ? '' : 'none';
    };
    document.getElementById('option').onchange = function() {
      document.getElementById('feedback').textContent = this.checked ? '已选择' : '未选择';
    };
    document.getElementById('word').onkeydown = function(e) {
      if(e.key==='Enter') document.getElementById('verify').click();
    };
    document.getElementById('verify').onclick = () => {
      document.getElementById('result').textContent = document.getElementById('word').value === '东' ? '答对了' : '再试试';
    };
  });
 """)
sys.stdout.buffer.write(buf.getvalue())
`,
  ],
  { input: makeEpub('Line', markup) },
);
const playwright = await import(process.env.PLAYWRIGHT || 'playwright-core');
const engine = process.env.ENGINE || 'chromium';
const book = {
  title: '小船练习册',
  bookKey: 'test',
  format: 'epub',
  fileSha256: 'edition',
  filePath: 'test.epub',
  progressHlc: 'v0',
  serverSeq: 0,
  hasFile: true,
  lastReadPosition: '',
  readingPercentage: 0,
  progressUpdateTimeIso: new Date(0).toISOString(),
};
const cacheDir = await mkdtemp(resolve(tmpdir(), 'anx-exercises-'));
const dev = await createServer({
  root: resolve('web_client'),
  cacheDir,
  // Chromium may deliver a pagehide keepalive after Playwright has already
  // disposed the page's network route. Never forward a fixture to Vite's
  // default development backend, even if one is listening on this machine.
  plugins: [
    {
      name: 'isolate-exercise-fixture',
      configureServer(server) {
        server.middlewares.use('/api', (req, res) => {
          req.resume();
          const time = req.method === 'POST' && req.url?.split('?')[0] === '/books/test/reading-time';
          res.writeHead(time ? 200 : 404, { 'Content-Type': 'application/json' });
          res.end('{}');
        });
      },
    },
  ],
  server: { host: '127.0.0.1', port: 0, hmr: false },
  logLevel: 'error',
});
let browser, page;
const guard = setTimeout(() => {
  console.error('browser check timed out');
  void browser?.close();
}, 45000);
try {
  await dev.listen();
  const url = 'http://127.0.0.1:' + dev.httpServer.address().port;
  browser = await (playwright.default ?? playwright)[engine].launch({
    executablePath: process.env.CHROME,
    args: engine === 'chromium' ? ['--disable-gpu', '--no-sandbox'] : [],
  });
  console.log(engine, browser.version());
  page = await browser.newPage({ viewport: { width: 1570, height: 900 }, reducedMotion: 'reduce' });
  page.setDefaultTimeout(7500);
  const errors = [],
    writes = [],
    notes = [];
  let library = 'one',
    loads = 0;
  page.on('pageerror', (e) => {
    errors.push(e.message);
    console.error('page error', e.message);
  });
  page.on('console', (e) => {
    if (e.type() === 'warning' || e.type() === 'error') {
      if (
        !/Blocked script execution|must not have|browsing context|no .allow-scripts.|sandboxed and the .allow-scripts./i.test(
          e.text(),
        )
      )
        console.log(e.type(), e.text().slice(0, 220));
    }
  });
  await page.addInitScript(() => {
    window.EventSource = class extends EventTarget {
      constructor() {
        super();
        queueMicrotask(() => this.dispatchEvent(new Event('ready')));
      }
      close() {}
    };
  });
  await page.route('**/*', (route) => {
    const req = route.request(),
      { origin, pathname } = new URL(req.url());
    if (origin !== url) return route.abort();
    if (pathname === '/book-interactions.js') loads++;
    if (!pathname.startsWith('/api/')) return route.continue();
    if (pathname.endsWith('/test.epub'))
      return route.fulfill({ contentType: 'application/epub+zip', body: epub });
    if (pathname === '/api/auth/me')
      return route.fulfill({ json: { deviceId: 'desk', libraryId: library, generation: '1' } });
    if (pathname === '/api/services/config')
      return route.fulfill({
        json: {
          ai: { activeProviderId: '', providers: [] },
          translate: {
            provider: 'ai',
            baseUrl: '',
            sourceLang: 'auto',
            targetLang: 'zh',
            defaultMode: 'off',
            stackedMobile: true,
          },
          tts: { engine: 'browser', baseUrl: '', model: '', voice: '', speed: 1 },
        },
      });
    if (pathname === '/api/books/test') return route.fulfill({ json: book });
    if (pathname.endsWith('/progress')) {
      const data = req.postDataJSON();
      writes.push(data);
      Object.assign(book, data, { progressHlc: 'v' + writes.length, serverSeq: writes.length + 1 });
      return route.fulfill({ json: book });
    }
    if (pathname.endsWith('/notes') && req.method() === 'POST') {
      const note = { ...req.postDataJSON(), bookKey: 'test', noteKey: 'note', serverSeq: 1 };
      notes.push(note);
      return route.fulfill({ json: note });
    }
    return route.fulfill({
      json: {
        payload: {},
        values: {},
        conflicts: [],
        items: [],
        notes,
        themes: [],
        groups: [],
        tags: [],
        books: [],
      },
    });
  });
  const enable = async (value) => {
    await page.goto(url + '/settings?section=reading');
    const toggle = page.getByRole('checkbox', { name: '允许 EPUB 运行脚本' });
    await toggle.waitFor();
    assert.equal(await toggle.isChecked(), !value);
    await toggle.setChecked(value);
    assert.equal(await toggle.isChecked(), value);
  };
  const doc = async () => {
    for (const f of page.frames())
      if (f.url().startsWith('blob:') && (await f.locator('#quote').count())) return f;
    throw Error('chapter unavailable');
  };
  const open = async () => {
    await page.goto(url + '/read/test');
    await page.waitForFunction(
      () =>
        document.querySelector('[data-epub-reader] iframe')?.contentWindow.reader?.view?.lastLocation?.cfi,
    );
    await delay(350);
    return doc();
  };
  const type = async (q, text) => {
    const chapter = await doc();
    await chapter.locator(q).fill(text);
    await chapter.locator('#verify').click();
    await chapter
      .locator('#result')
      .filter({ hasText: text === '东' ? '答对了' : '再试试' })
      .waitFor();
  };
  const snapshot = () =>
    page.evaluate(() => {
      const iframe = document.querySelector('[data-epub-reader] iframe');
      const { view } = iframe.contentWindow.reader;
      const { doc } = view.renderer.getContents()[0];
      const rect = doc.querySelector('#quote').getBoundingClientRect();
      const box = iframe.getBoundingClientRect();
      return {
        position: view.lastLocation.cfi,
        chapter: [rect.x, rect.y, rect.width, rect.height],
        reader: [box.x, box.y, box.width, box.height],
        columns: getComputedStyle(doc.documentElement).columnWidth,
      };
    });
  const image = (name) =>
    process.env.EVIDENCE && page.screenshot({ path: process.env.EVIDENCE + '/' + name + '.png' });
  let chapter = await open();
  assert.equal(await chapter.locator('#out').textContent(), '等待互动');
  assert.equal(await chapter.locator('#state').textContent(), '静态页');
  assert.equal(loads, 0);
  console.log('PASS default off, no exercise code requested');
  await enable(true);
  chapter = await open();
  await chapter.locator('#state').filter({ hasText: '习题已载入' }).waitFor();
  assert.equal(await chapter.locator('#out').textContent(), '准备好了');
  const sandbox = await page.evaluate(() => {
    const w = document.querySelector('[data-epub-reader] iframe').contentWindow;
    const frame = w.document.querySelector('iframe[sandbox="allow-scripts"]');
    const doc = w.reader.view.renderer.getContents()[0].doc;
    return {
      chapter: doc.defaultView.frameElement.getAttribute('sandbox'),
      hidden: frame.hidden,
      originIsolated: !frame.sandbox.contains('allow-same-origin'),
      localOnly: frame.srcdoc.includes("default-src 'none'") && frame.referrerPolicy === 'no-referrer',
    };
  });
  assert.deepEqual(sandbox, {
    chapter: 'allow-same-origin',
    hidden: true,
    originIsolated: true,
    localOnly: true,
  });
  await chapter.locator('#check').click();
  await chapter.locator('#answer').waitFor();
  await chapter.locator('#check').filter({ hasText: '隐藏答案' }).waitFor();
  await chapter.locator('#again').click();
  await chapter.locator('#out').filter({ hasText: '已重试' }).waitFor();
  const hint = chapter.locator('#hints');
  assert.equal(await hint.isVisible(), false);
  await chapter.locator('#hint').click();
  await hint.waitFor({ state: 'visible', timeout: 1800 });
  await chapter.locator('#hint').click();
  await hint.waitFor({ state: 'hidden', timeout: 1800 });
  console.log('PASS inline display toggle from the first press');
  await type('#word', '北');
  const original = await snapshot();
  const field = chapter.locator('#word');
  await field.fill('ab');
  await field.press('ArrowLeft');
  await field.press('Space');
  await delay(240);
  assert.equal(await field.evaluate((input) => input.value), 'a b');
  assert.deepEqual(await snapshot(), original);
  await field.fill('东');
  await field.press('Enter');
  await chapter.locator('#result').filter({ hasText: '答对了' }).waitFor();
  await chapter.locator('label[for=option]').click();
  await chapter.locator('#feedback').filter({ hasText: '已选择' }).waitFor();
  assert.ok(await chapter.locator('#option').evaluate((input) => input.checked));
  await chapter.locator('#option').click();
  await chapter.locator('#feedback').filter({ hasText: '未选择' }).waitFor();
  assert.ok(!(await chapter.locator('#option').evaluate((input) => input.checked)));
  await chapter.locator('summary').click();
  await chapter.locator('details[open] p').waitFor();
  await chapter.locator('summary').click();
  await chapter.locator('details:not([open])').waitFor();
  console.log('PASS exercise arrows and space edit without paging, Enter, label, checkbox, details');
  await type('#word', '东');
  await image('01-exercise');
  console.log(
    'PASS local external script, inline listener, click, input and answer on the primary chapter',
    sandbox,
  );
  const before = await snapshot();
  const center = async () => {
    await page.mouse.click(790, 480);
    await delay(380);
  };
  const toolbar = page.locator('.anx-reader-header');
  const initial = await toolbar.isVisible();
  await center();
  assert.notEqual(await toolbar.isVisible(), initial);
  assert.deepEqual(await snapshot(), before);
  await image('02-toggle');
  await center();
  assert.equal(await toolbar.isVisible(), initial);
  assert.deepEqual(await snapshot(), before);
  console.log('PASS layout and location across double-page toolbar toggles', before);
  if (!initial) await center();
  // Select in the displayed text, not the isolated script document.
  const range = await chapter.locator('#quote').evaluate((p) => {
    const range = p.ownerDocument.createRange();
    range.setStart(p.firstChild, 0);
    range.setEnd(p.firstChild, 5);
    const rect = range.getBoundingClientRect();
    return { start: rect.left + 1, end: rect.right - 1, y: (rect.top + rect.bottom) / 2 };
  });
  // Foliate keeps its page iframe under a closed shadow root, use its own
  // document coordinates relative to the main reading frame.
  const point = await page.evaluate(() => {
    const iframe = document.querySelector('[data-epub-reader] iframe');
    const doc = iframe.contentWindow.reader.view.renderer.getContents()[0].doc;
    const rect = doc.querySelector('#quote').getBoundingClientRect();
    const chapter = doc.defaultView.frameElement.getBoundingClientRect();
    const host = iframe.getBoundingClientRect();
    return { x: host.left + chapter.left + rect.left, y: host.top + chapter.top + rect.top };
  });
  const origin = await chapter
    .locator('#quote')
    .evaluate((p) => ({ x: p.getBoundingClientRect().x, y: p.getBoundingClientRect().y }));
  const x = point.x - origin.x,
    y = point.y - origin.y;
  if (engine === 'chromium') {
    // Use native input for text selection. Playwright's drag-and-drop
    // helper can wait indefinitely for dragstart in a non-scriptable frame.
    const cdp = await page.context().newCDPSession(page);
    const pointEvent = (type, left, count, pressed) =>
      cdp.send('Input.dispatchMouseEvent', {
        type,
        x: left,
        y: y + range.y,
        button: 'left',
        buttons: pressed ? 1 : 0,
        clickCount: count,
      });
    await pointEvent('mouseMoved', x + range.start, 0, false);
    await pointEvent('mousePressed', x + range.start, 1, true);
    for (let i = 1; i <= 8; i++)
      await pointEvent('mouseMoved', x + range.start + ((range.end - range.start) * i) / 8, 0, true);
    await pointEvent('mouseReleased', x + range.end, 1, false);
    await cdp.detach();
  } else {
    await page.mouse.move(x + range.start, y + range.y);
    await page.mouse.down();
    await page.mouse.move(x + range.end, y + range.y, { steps: 10 });
    await page.mouse.up();
  }
  const selected = await page.evaluate(() =>
    document
      .querySelector('iframe')
      .contentWindow.reader.view.renderer.getContents()[0]
      .doc.getSelection()
      .toString(),
  );
  assert.ok(selected.length >= 4 && '海面上出现了一条银色的弧线'.startsWith(selected));
  await page.getByRole('button', { name: '标记', exact: true }).click();
  for (let i = 0; i < 20 && !notes.length; i++) await delay(50);
  assert.equal(notes.length, 1);
  assert.equal(notes[0].content, selected);
  assert.match(notes[0].cfi, /^epubcfi/);
  assert.equal(await page.getByText(/条待同步/).count(), 0);
  console.log('PASS visible chapter drag, highlight, original CFI and no pending banner', notes[0].cfi);
  if (!(await toolbar.isVisible())) await center();
  await page.getByTitle('下一页 (→)').click();
  await page.waitForFunction(
    (cfi) => document.querySelector('iframe').contentWindow.reader.view.lastLocation.cfi !== cfi,
    before.position,
  );
  await delay(1900);
  assert.ok(writes.length);
  const saved = book.lastReadPosition;
  await open();
  assert.ok(
    await page.evaluate(
      async (cfi) => (await document.querySelector('iframe').contentWindow.__anxBookmark([cfi])) === cfi,
      saved,
    ),
  );
  console.log('PASS restored the active page after reopening');
  const mainFrame = () => page.frames().find((f) => f.url().includes('reader-frame.html'));
  await mainFrame().evaluate(() => window.reader.view.goTo('b.xhtml'));
  await page.waitForFunction(
    () => document.querySelector('iframe').contentWindow.reader.view.renderer.getContents()[0]?.index === 1,
  );
  await delay(220);
  assert.equal(await mainFrame().locator('iframe[sandbox="allow-scripts"]').count(), 0);
  await mainFrame().evaluate(() => window.reader.view.goTo('a.xhtml'));
  await page.waitForFunction(
    () => document.querySelector('iframe').contentWindow.reader.view.renderer.getContents()[0]?.index === 0,
  );
  await (await doc()).locator('#state').filter({ hasText: '习题已载入' }).waitFor();
  assert.equal(await mainFrame().locator('iframe[sandbox="allow-scripts"]').count(), 1);
  console.log('PASS release former chapter runner and restore exercises when returning');
  // Open the same book as a passive secondary frame. Its style cannot grant script access.
  const preview = await mainFrame().evaluate(() => {
    const url = new URL(location.href);
    const style = JSON.parse(url.searchParams.get('style'));
    url.searchParams.set('style', JSON.stringify({ ...style, allowScript: true }));
    url.searchParams.set('initialCfi', '""');
    url.searchParams.set('frameToken', 'preview');
    return url.href;
  });
  const passive = await browser.newPage();
  passive.setDefaultTimeout(10000);
  await passive.route('**/*', (route) => {
    const { origin, pathname } = new URL(route.request().url());
    if (origin !== url) return route.abort();
    if (pathname.endsWith('/test.epub'))
      return route.fulfill({ contentType: 'application/epub+zip', body: epub });
    if (pathname.startsWith('/api/')) return route.fulfill({ json: {} });
    return route.continue();
  });
  await passive.goto(preview);
  await passive.waitForFunction(() =>
    window.reader?.view?.renderer.getContents()[0]?.doc?.querySelector('#out'),
  );
  assert.ok(
    await passive.evaluate(
      () =>
        !window.reader.view.book.allowScript &&
        !document.querySelector('iframe[sandbox="allow-scripts"]') &&
        window.reader.view.renderer.getContents()[0].doc.querySelector('#out').textContent === '等待互动',
    ),
  );
  await passive.close();
  console.log('PASS passive frame has no active code; style URL cannot enable it');
  await page.goto(url + '/settings?section=reading');
  await delay(150);
  book.lastReadPosition = '';
  await enable(false);
  chapter = await open();
  assert.equal(await chapter.locator('#out').textContent(), '等待互动');
  await enable(true);
  library = 'two';
  chapter = await open();
  assert.equal(await chapter.locator('#out').textContent(), '等待互动');
  assert.equal(await chapter.locator('#state').textContent(), '静态页');
  assert.deepEqual(errors, []);
  console.log('PASS disable, other library stays off');
  // With the extra warning button, none of the adjacent reader actions
  // should leave the viewport or be covered by an overlay.
  await page.setViewportSize({ width: 320, height: 674 });
  await delay(350);
  if (!(await toolbar.isVisible())) await page.mouse.click(160, 340);
  await toolbar.waitFor();
  const narrow = await snapshot();
  const actions = toolbar.locator('.anx-reader-actions > button');
  const controls = async (count) => {
    assert.equal(await actions.count(), count);
    for (const control of await actions.all()) {
      const rect = await control.boundingBox();
      assert.ok(rect && rect.x >= 0 && rect.x + rect.width <= 320 && rect.width >= 28);
      await control.click({ trial: true, timeout: 1400 });
    }
  };
  await controls(9);
  await page.evaluate(() => {
    Object.defineProperty(navigator, 'onLine', { configurable: true, value: false });
    window.dispatchEvent(new Event('offline'));
  });
  const warning = toolbar.locator('[data-reading-alert=warning]');
  await warning.waitFor();
  const alertTone = await warning.locator('svg').evaluate((icon) => getComputedStyle(icon).stroke);
  assert.equal(alertTone, 'rgb(186, 26, 26)');
  console.log('PASS offline alert stroke', alertTone);
  await controls(10);
  assert.deepEqual(
    await actions.evaluateAll((items) => items.slice(-6).map((b) => b.dataset.readingAlert || b.title)),
    ['聚焦阅读', '排版与主题', '书内搜索', 'warning', '笔记与想法', '目录与书签'],
  );
  assert.deepEqual(await snapshot(), narrow);
  await image('03-narrow-warning');
  await warning.click();
  const details = page.getByRole('dialog', { name: '同步详情' });
  await details.waitFor();
  await page.keyboard.press('Escape');
  await details.waitFor({ state: 'hidden' });
  assert.deepEqual(await snapshot(), narrow);
  console.log(
    'PASS 320px controls with and without a connection warning, preview and dismissal stay on the page',
  );
} catch (error) {
  console.error(error);
  if (page && !page.isClosed()) {
    console.error(
      'frames',
      page.frames().map((f) => f.url().split('?')[0].slice(0, 60)),
    );
    console.error('screen', (await page.locator('body').innerText()).slice(0, 250));
    for (const f of page.frames())
      if (f.url().startsWith('blob:')) console.error((await f.locator('body').innerText()).slice(0, 150));
    if (process.env.EVIDENCE) await page.screenshot({ path: process.env.EVIDENCE + '/failed.png' });
  }
  throw error;
} finally {
  clearTimeout(guard);
  await browser?.close();
  await dev.close();
  await rm(cacheDir, { recursive: true, force: true });
}

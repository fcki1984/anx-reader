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
import { createMockState } from './cloud_browser_mock_state.mjs';

const markup = [
  '<h1 id="title">翻页与互动练习</h1>',
  '<script type="text/javascript">document.documentElement.dataset.bookRan="yes"</script>',
  '<p id="quote">海面上出现了一条银色的弧线，船驶向港口。</p>',
  '<p><button id="check">查看答案</button><a role="doc-noteref" id="reference" href="a.xhtml#note">[1]</a></p>',
  '<p id="answer" hidden="hidden">东边</p>',
  '<p><button id="again" onclick="document.getElementById(&quot;out&quot;).textContent=&quot;已重试&quot;">重试</button></p>',
  '<p id="out">等待互动</p><p id="state">静态页</p><span id="privacy" hidden="hidden">静态</span>',
  '<p><button id="hint">显示提示</button></p><p id="hints" style="display: none">提示内容</p>',
  '<p><input type="text" id="word" value="" /><button id="verify">核对</button></p>',
  '<output id="result">未答题</output>',
  '<p><input type="checkbox" id="option" /><label for="option">第二问</label><span id="feedback">未选择</span></p>',
  '<details id="more"><summary>提示</summary><p>从哪边出发？</p></details>',
  '<script src="exercise.js" type="text/javascript"></script>',
  '<script type="text/javascript">document.addEventListener("DOMContentLoaded", function () {document.getElementById("out").textContent="准备好了"});</script>',
  '<p>阅读练习，与其他书页相同。</p>'.repeat(70),
  '<aside id="note" role="doc-footnote">脚注原文</aside>',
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
    document.getElementById('privacy').textContent = JSON.stringify([
      window.origin, document.baseURI.startsWith('blob:') && !document.baseURI.includes('?'), document.referrer,
      document.querySelector('meta[http-equiv]').content.includes("default-src 'none'"),
      typeof window.flutter_inappwebview, typeof window.chrome?.webview,
    ]);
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
const fixedEpub = execFileSync(
  'python3',
  ['-c', `
from zipfile import ZipFile, ZIP_DEFLATED
import io,sys
buf=io.BytesIO()
with ZipFile(io.BytesIO(sys.stdin.buffer.read())) as orig, ZipFile(buf,'w',compression=ZIP_DEFLATED) as z:
 for name in orig.namelist():
  content=orig.read(name)
  if name=='content.opf': content=content.replace(b'</metadata>',b'<meta property="rendition:layout">pre-paginated</meta></metadata>')
  if name.endswith('.xhtml'): content=content.replace(b'</head>',b'<meta name="viewport" content="width=640,height=600"/></head>')
  z.writestr(name,content)
sys.stdout.buffer.write(buf.getvalue())
`],
  { input: makeEpub('Fixed', [
    '<button id="inline" onclick="document.getElementById(&quot;response&quot;).textContent=&quot;done&quot;">Try</button>',
    '<p id="response">ready</p>',
    '<a id="url" href="java&#x09;script:void(0)">Link</a>',
    '<img id="image" alt="image" onerror="this.hidden=true" />',
  ].join('')) },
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
  server: {
    host: '127.0.0.1', port: 0, hmr: false,
    // Apply the same base policy as AnxCloudApp. A srcdoc frame cannot
    // rely on setting an about:blank base under this policy.
    headers: { 'Content-Security-Policy': "object-src 'none'; base-uri 'self'; frame-ancestors 'self'; form-action 'self'" },
  },
  logLevel: 'error',
});
let browser, page;
const guard = setTimeout(() => {
  console.error('browser check timed out');
  void browser?.close();
}, 90000);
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
  page.setDefaultNavigationTimeout(20000); // Includes a cold Vite dependency transform.
  const errors = [],
    writes = [],
    notes = [];
  const mockState = createMockState();
  const shared = new Map();
  let library = 'one',
    loads = 0;
  page.on('pageerror', (e) => {
    errors.push(e.message);
    console.error('page error', e.message);
  });
  page.on('console', (e) => {
    if (e.type() === 'warning' || e.type() === 'error') {
      if (/Blocked script execution|no .allow-scripts.|sandboxed and the .allow-scripts./i.test(e.text()))
        errors.push(e.text());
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
    if (pathname.endsWith('/book-interactions.js')) loads++;
    if (!pathname.startsWith('/api/')) return route.continue();
    if (pathname.endsWith('/test.epub'))
      return route.fulfill({ contentType: 'application/epub+zip', body: epub });
    if (pathname === '/api/web/state') return mockState(route);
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
    if (pathname === '/api/preferences/reading' && req.method() === 'PATCH') {
      const changes = req.postDataJSON();
      assert.deepEqual(Object.keys(changes), ['epubIsolatedExercises']);
      assert.equal(typeof changes.epubIsolatedExercises, 'boolean');
      shared.set(library, changes);
      return route.fulfill({ json: { values: changes, conflicts: [] } });
    }
    if (pathname === '/api/preferences/values/reading')
      return route.fulfill({ json: { values: shared.get(library) ?? {}, conflicts: [] } });
    if (pathname === '/api/books/test') return route.fulfill({ json: book });
    if (pathname.endsWith('/opened'))
      return route.fulfill({ json: { lastReadAtIso: req.postDataJSON().readAt } });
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
    await page.waitForFunction(() => Array.from(document.querySelectorAll('input[type=checkbox]')).some(
      input => input.closest('label')?.textContent.includes('允许 EPUB 运行脚本') && !input.disabled));
    assert.equal(await toggle.isChecked(), !value);
    await toggle.click();
    await page.waitForFunction(expected => Array.from(document.querySelectorAll('input[type=checkbox]')).some(
      input => input.closest('label')?.textContent.includes('允许 EPUB 运行脚本') &&
        !input.disabled && input.checked === expected), value);
    assert.equal(await toggle.isChecked(), value);
  };
  // Inspect the chapter via the host and use native pointer/key events.
  // Playwright's injected helpers trigger script-blocked errors on a pure
  // HTML sandbox as well (WebKit locator.click, Chromium locator.evaluate).
  const chapterInput = (host) => {
    const click = async (selector) => {
      const [x, y] = await host.evaluate((selector) => {
        const iframe = document.querySelector('[data-epub-reader] iframe');
        const w = iframe?.contentWindow ?? window;
        const box = iframe?.getBoundingClientRect();
        const { doc } = w.reader.view.renderer.getContents().find(({ doc }) => doc?.querySelector(selector));
        const frame = doc.defaultView.frameElement;
        const rect = frame.getBoundingClientRect();
        const target = doc.querySelector(selector).getBoundingClientRect();
        return [
          (box?.left ?? 0) + rect.left + (target.x + target.width / 2) * rect.width / frame.offsetWidth,
          (box?.top ?? 0) + rect.top + (target.y + target.height / 2) * rect.height / frame.offsetHeight,
        ];
      }, selector);
      await host.mouse.click(x, y);
    };
    return {
      click,
      async fill(selector, value) {
        await click(selector);
        await host.keyboard.press('ControlOrMeta+a');
        await host.keyboard.insertText(value);
      },
      text: (selector) => host.evaluate((selector) => {
        const w = document.querySelector('[data-epub-reader] iframe')?.contentWindow ?? window;
        return w.reader.view.renderer.getContents()[0].doc.querySelector(selector).textContent;
      }, selector),
      wait: (selector, text, visible = true) => host.waitForFunction(([selector, text, visible]) => {
        const w = document.querySelector('[data-epub-reader] iframe')?.contentWindow ?? window;
        const node = w.reader.view.renderer.getContents()[0]?.doc?.querySelector(selector);
        return node && !!node.getClientRects().length === visible && (!text || node.textContent === text);
      }, [selector, text, visible]),
    };
  };
  const chapter = chapterInput(page);
  const open = async () => {
    await page.goto(url + '/read/test');
    await page.waitForFunction(
      () =>
        document.querySelector('[data-epub-reader] iframe')?.contentWindow.reader?.view?.lastLocation?.cfi,
    );
    await delay(350);
  };
  const type = async (q, text) => {
    await chapter.fill(q, text);
    await chapter.click('#verify');
    await chapter.wait('#result', text === '东' ? '答对了' : '再试试');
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
  await page.addInitScript(() => {
    if (self === top) localStorage.setItem(JSON.stringify(['epub.allowScripts', 'one', '1']), '1');
  });
  const passiveState = (host) => host.evaluate(() => {
    const w = window.reader ? window : document.querySelector('[data-epub-reader] iframe').contentWindow;
    const { doc } = w.reader.view.renderer.getContents()[0];
    return {
      scripts: Array.from(doc.querySelectorAll('script'), (s) => [s.type, s.textContent, s.getAttribute('src')]),
      handlers: doc.querySelectorAll('[onclick],[onload],[oninput]').length,
      ran: !!doc.documentElement.dataset.bookRan,
      beforeQuote: doc.getElementById('quote').previousElementSibling.localName,
    };
  });
  const expectedPassive = {
    scripts: Array.from({ length: 3 }, () => ['application/x-anx-inert', '', null]),
    handlers: 0, ran: false, beforeQuote: 'script',
  };
  await open();
  assert.deepEqual(await passiveState(page), expectedPassive);
  assert.equal(await chapter.text('#out'), '等待互动');
  assert.equal(await chapter.text('#state'), '静态页');
  assert.equal(loads, 0);
  console.log('PASS default off, no exercise code requested');
  await enable(true);
  await open();
  await chapter.wait('#state', '习题已载入');
  assert.equal(loads, 1, 'load only the shared exercise module');
  assert.deepEqual(await passiveState(page), expectedPassive);
  assert.equal(await chapter.text('#out'), '准备好了');
  const sandbox = await page.evaluate(() => {
    const w = document.querySelector('[data-epub-reader] iframe').contentWindow;
    const frame = w.document.querySelector('iframe[sandbox="allow-scripts"]');
    const doc = w.reader.view.renderer.getContents()[0].doc;
    return {
      chapter: doc.defaultView.frameElement.getAttribute('sandbox'),
      hidden: frame.hidden,
      originIsolated: !frame.sandbox.contains('allow-same-origin'),
      localOnly: frame.src.startsWith('blob:') && frame.referrerPolicy === 'no-referrer',
    };
  });
  const expectedPrivacy = ['null', true, '', true, 'undefined', 'undefined'];
  assert.deepEqual(JSON.parse(await chapter.text('#privacy')), expectedPrivacy);
  assert.deepEqual(sandbox, {
    chapter: 'allow-same-origin',
    hidden: true,
    originIsolated: true,
    localOnly: true,
  });
  await chapter.click('#reference');
  const readerHost = page.frames().find((frame) => frame.url().includes('reader-frame.html'));
  await readerHost.locator('#footnote-dialog').waitFor({ state: 'visible' });
  assert.equal(await readerHost.evaluate(() =>
    document.querySelector('#footnote-dialog foliate-view').renderer.getContents()[0].doc.body.textContent.trim()), '脚注原文');
  assert.equal(await readerHost.locator('iframe[sandbox="allow-scripts"]').count(), 1);
  await readerHost.locator('#close-note').click();
  await readerHost.locator('#footnote-dialog').waitFor({ state: 'hidden' });
  console.log('PASS footnote in passive view without a second runner');
  await chapter.click('#check');
  await chapter.wait('#answer');
  await chapter.wait('#check', '隐藏答案');
  await chapter.click('#again');
  await chapter.wait('#out', '已重试');
  await chapter.wait('#hints', null, false);
  await chapter.click('#hint');
  await chapter.wait('#hints');
  await chapter.click('#hint');
  await chapter.wait('#hints', null, false);
  console.log('PASS inline display toggle from the first press');
  await type('#word', '北');
  const original = await snapshot();
  const answerField = (id, field) => readerHost.evaluate(([id, field]) =>
    window.reader.view.renderer.getContents()[0].doc.getElementById(id)[field], [id, field]);
  await chapter.fill('#word', 'ab');
  await page.keyboard.press('ArrowLeft');
  await page.keyboard.press('Space');
  await delay(240);
  assert.equal(await answerField('word', 'value'), 'a b');
  assert.deepEqual(await snapshot(), original);
  await chapter.fill('#word', '东');
  await page.keyboard.press('Enter');
  await chapter.wait('#result', '答对了');
  await chapter.click('label[for=option]');
  await chapter.wait('#feedback', '已选择');
  assert.ok(await answerField('option', 'checked'));
  await chapter.click('#option');
  await chapter.wait('#feedback', '未选择');
  assert.ok(!(await answerField('option', 'checked')));
  await chapter.click('summary');
  await chapter.wait('details[open] p');
  await chapter.click('summary');
  await chapter.wait('details:not([open])');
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
  const { range, x, y } = await page.evaluate(() => {
    const iframe = document.querySelector('[data-epub-reader] iframe');
    const doc = iframe.contentWindow.reader.view.renderer.getContents()[0].doc;
    const p = doc.querySelector('#quote');
    const selection = doc.createRange();
    selection.setStart(p.firstChild, 0);
    selection.setEnd(p.firstChild, 5);
    const rect = selection.getBoundingClientRect();
    const chapter = doc.defaultView.frameElement.getBoundingClientRect();
    const host = iframe.getBoundingClientRect();
    return {
      range: { start: rect.left + 1, end: rect.right - 1, y: (rect.top + rect.bottom) / 2 },
      x: host.left + chapter.left, y: host.top + chapter.top,
    };
  });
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
  // The inert script remains the second body element, so the third
  // element (the quote) retains its original CFI even after interaction.
  assert.match(notes[0].cfi, /^epubcfi\(\/6\/2!\/4\/6\[quote\]/);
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
  await chapter.wait('#state', '习题已载入');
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

  // Load the actual native reader shell with the same EPUB and a synthetic
  // main-frame-only host. Native never grants exercises through URL options.
  const nativeUrl = new URL(preview);
  nativeUrl.pathname = '/foliate-js/index.html';
  nativeUrl.searchParams.delete('hostFile');
  nativeUrl.searchParams.set('url', JSON.stringify(url + '/fixture/test.epub'));
  const native = await browser.newPage(engine === 'webkit' ? { userAgent: 'Mac OS X AppleWebKit/617.1' } : {});
  native.setDefaultTimeout(7500);
  native.on('pageerror', (e) => { errors.push(e.message); console.error('native', e.message); });
  native.on('console', (e) => {
    if (e.type() === 'error') { errors.push(e.text()); console.error('native', e.text().slice(0, 220)); }
  });
  await native.route('**/*', (route) => {
    const { origin, pathname, protocol } = new URL(route.request().url());
    if (origin !== url) return route.abort();
    // WebKit also sends same-origin, in-memory chapter URLs to this route.
    if (protocol === 'blob:') return route.continue();
    if (pathname === '/fixture/test.epub' || pathname === '/fixture/fixed.epub')
      return route.fulfill({ contentType: 'application/epub+zip', body: pathname.endsWith('fixed.epub') ? fixedEpub : epub });
    if (!pathname.startsWith('/foliate-js/')) return route.abort();
    return route.continue();
  });
  await native.addInitScript(() => {
    if (self !== top) {
      // Raw platform transports can remain even when plugin scripts and
      // the privileged callHandler are configured for the main frame only.
      window.flutter_inappwebview ??= { _callHandler() {} };
      window.chrome ??= {};
      window.chrome.webview = { postMessage() {} };
      return;
    }
    window.flutter_inappwebview = { callHandler: async (name) => {
      if (name === 'onLoadEnd') window.nativeReady = true;
      if (name === 'onMetadata') window.metadataReady = true;
    } };
  });
  await native.goto(nativeUrl.href);
  await native.waitForFunction(() => window.nativeReady);
  assert.deepEqual(await passiveState(native), expectedPassive);
  assert.equal(await native.locator('iframe[sandbox="allow-scripts"]').count(), 0);
  await native.evaluate(() => window.__anxEnableExercises());
  const nativeText = (id, value) => native.waitForFunction(([id, value]) =>
    window.reader.view.renderer.getContents()[0]?.doc?.getElementById(id)?.textContent === value, [id, value]);
  await nativeText('state', '习题已载入');
  await nativeText('privacy', JSON.stringify(expectedPrivacy));
  const active = chapterInput(native);
  await active.fill('#word', '东');
  await active.click('#verify');
  await nativeText('result', '答对了');
  assert.deepEqual(await passiveState(native), expectedPassive);
  assert.equal(await native.evaluate(() =>
    window.reader.view.renderer.getContents()[0].doc.defaultView.frameElement.getAttribute('sandbox')), 'allow-same-origin');
  nativeUrl.searchParams.set('importing', 'true');
  await native.goto(nativeUrl.href);
  await native.waitForFunction(() => window.metadataReady);
  await native.evaluate(() => window.__anxEnableExercises());
  assert.equal(await native.locator('iframe[sandbox="allow-scripts"]').count(), 0);
  console.log('PASS native shell same restricted runner and answer, legacy style and metadata import stay passive');

  nativeUrl.searchParams.set('importing', 'false');
  nativeUrl.searchParams.set('url', JSON.stringify(url + '/fixture/fixed.epub'));
  await native.goto(nativeUrl.href);
  await native.waitForFunction(() => window.nativeReady);
  const fixedState = await native.evaluate(() => {
    const view = window.reader.view;
    const { doc } = view.renderer.getContents().find(({ doc }) => doc?.getElementById('inline'));
    return [view.isFixedLayout, doc.defaultView.frameElement.getAttribute('sandbox'),
      doc.querySelectorAll('[onclick],[onerror],#url[href]').length];
  });
  assert.deepEqual(fixedState, [true, 'allow-same-origin', 0]);
  await native.evaluate(() => window.__anxEnableExercises());
  await native.locator('iframe[sandbox="allow-scripts"]').waitFor({ state: 'attached' });
  await active.click('#inline');
  await native.waitForFunction(() => window.reader.view.renderer.getContents().some(({ doc }) =>
    doc?.getElementById('response')?.textContent === 'done'));
  console.log('PASS fixed-layout chapter with only inline handlers remains interactive, script URLs removed');

  // A misconfigured embedding WebView must fail closed even if the host
  // tries to authorize a book while still exposing a bridge in subframes.
  await native.addInitScript(() => {
    if (self !== top) window.flutter_inappwebview = { callHandler() {} };
  });
  nativeUrl.searchParams.set('url', JSON.stringify(url + '/fixture/test.epub'));
  await native.goto(nativeUrl.href);
  await native.waitForFunction(() => window.nativeReady);
  await native.evaluate(() => window.__anxEnableExercises());
  await native.locator('iframe[sandbox="allow-scripts"]').waitFor({ state: 'attached' });
  await delay(260);
  await nativeText('state', '静态页');
  assert.deepEqual(await passiveState(native), expectedPassive);
  await native.close();
  console.log('PASS no book code executes when a WebView leaks the host bridge into the exercise frame');
  await page.goto(url + '/settings?section=reading');
  await delay(150);
  book.lastReadPosition = '';
  await enable(false);
  await open();
  assert.equal(await chapter.text('#out'), '等待互动');
  await enable(true);
  library = 'two';
  await open();
  assert.equal(await chapter.text('#out'), '等待互动');
  assert.equal(await chapter.text('#state'), '静态页');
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
  await controls(10);
  const readerBeforeWarning = await page.locator('[data-epub-reader] iframe').boundingBox();
  // A real disconnect pauses the cloud library and removes the reader. Keep
  // this layout check on an unconfirmed write warning instead.
  await page.evaluate(() => {
    window.dispatchEvent(new CustomEvent('anx:reading-outbox', { detail: 'storage' }));
  });
  const warning = toolbar.locator('[data-reading-alert=warning]');
  await warning.waitFor();
  const alertTone = await warning.locator('svg').evaluate((icon) => getComputedStyle(icon).stroke);
  assert.equal(alertTone, 'rgb(186, 26, 26)');
  console.log('PASS unconfirmed-write warning stroke', alertTone);
  assert.deepEqual(await page.locator('[data-epub-reader] iframe').boundingBox(), readerBeforeWarning);
  await controls(10);
  assert.deepEqual(
    await actions.evaluateAll((items) => items.map((b) => b.title)),
    ['并排阅读', '双语翻译与平行对照', '聚焦阅读', '书内搜索', '书内 AI 对话', '笔记与想法', 'TTS 语音朗读', '排版与主题', '目录与书签', '更多阅读操作'],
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

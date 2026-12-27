// Run from the repository root. SafariDriver is part of macOS. No browser download.
import assert from 'node:assert/strict';
import { execFileSync, spawn, spawnSync } from 'node:child_process';
import { once } from 'node:events';
import { mkdir, mkdtemp, rm, writeFile } from 'node:fs/promises';
import { createServer } from 'node:net';
import { tmpdir } from 'node:os';
import { join, resolve } from 'node:path';
import { setTimeout as delay } from 'node:timers/promises';
import { createServer as vite } from '../web_client/node_modules/vite/dist/node/index.js';
import { makeEpub } from './cloud_browser_epub_fixture.mjs';

const host = '127.0.0.1';
async function freePort() {
  const socket = createServer().listen(0, host);
  await once(socket, 'listening');
  const { port } = socket.address();
  socket.close();
  await once(socket, 'close');
  return port;
}

async function until(label, check, ms = 25000) {
  const end = Date.now() + ms;
  do {
    const value = await check();
    if (value) return value;
    await delay(200);
  } while (Date.now() < end);
  throw Error('Timed out waiting for ' + label);
}

function child(cmd, args, cwd) {
  return spawn(cmd, args, { cwd, detached: true, stdio: ['ignore', 'ignore', 'inherit'] });
}

function stop(proc) {
  if (proc?.pid && proc.exitCode === null) {
    try {
      process.kill(-proc.pid, 'SIGTERM');
    } catch (e) {
      if (e.code !== 'ESRCH') throw e;
    }
  }
}

// Two distinct PNGs, generated in memory without system fonts or image tools.
function comic() {
  return execFileSync('python3', [
    '-c',
    `
import io, struct, sys, zipfile, zlib
def chunk(tag, data):
    return struct.pack('>I',len(data))+tag+data+struct.pack('>I',zlib.crc32(tag+data))
buf=io.BytesIO()
with zipfile.ZipFile(buf,'w') as archive:
    for i, width in enumerate((320, 400), 1):
        header=struct.pack('>IIBBBBB',width,480,8,2,0,0,0)
        rows=b''.join(b'\\0'+bytes((80*i, y//2, 200)) * width for y in range(480))
        png=b'\\x89PNG\\r\\n\\x1a\\n'+chunk(b'IHDR',header)+chunk(b'IDAT',zlib.compress(rows))+chunk(b'IEND',b'')
        archive.writestr(str(i)+'.png',png)
sys.stdout.buffer.write(buf.getvalue())
`,
  ]);
}

// The only endpoints are loopback processes created for this invocation.
export async function checkSafari(port, evidence) {
  const out = resolve(evidence);
  await mkdir(out, { recursive: true });
  const dir = await mkdtemp(join(tmpdir(), 'anx-safari-'));
  let session = '',
    server,
    dev,
    offline = false,
    interrupted = 0,
    authenticated = false;
  async function wd(path, body, method = body === undefined ? 'GET' : 'POST') {
    const res = await fetch(`http://${host}:${port}${session}${path}`, {
      method,
      headers: { 'Content-Type': 'application/json' },
      body: JSON.stringify(body),
      signal: AbortSignal.timeout(45000),
    });
    const { value } = await res.json();
    if (!res.ok) throw Error(`WebDriver ${path}: ${value.error} ${value.message}`);
    return value;
  }
  async function run(fn, ...args) {
    const response = await wd('/execute/async', {
      script: `const done = arguments[1];
        Promise.resolve().then(() => (${fn})(...arguments[0]))
          .then(result => done({ result: result ?? null }), e => done({ error: String(e) }));`,
      args: [args],
    });
    if (response.error) throw Error(response.error);
    return response.result;
  }
  async function drag({ left, right, y }) {
    const move = (x) => ({ type: 'pointerMove', origin: 'viewport', x, y, duration: 160 });
    await wd('/actions', {
      actions: [
        {
          type: 'pointer',
          id: 'reader',
          parameters: { pointerType: 'mouse' },
          actions: [
            move(left),
            { type: 'pointerDown', button: 0 },
            { type: 'pause', duration: 150 },
            move(Math.round((left + right) / 2)),
            move(right),
            { type: 'pause', duration: 150 },
            { type: 'pointerUp', button: 0 },
          ],
        },
      ],
    });
  }
  const go = (url) => wd('/url', { url });
  const screenshot = async (name) =>
    writeFile(join(out, name + '.png'), Buffer.from(await wd('/screenshot'), 'base64'));
  const find = (value) =>
    until(value, async () => (await wd('/elements', { using: 'css selector', value }))[0]);
  async function input(value, text) {
    const element = await find(value);
    const id = element['element-6066-11e4-a52e-4f735466cecf'];
    await wd(`/element/${id}/${text ? 'value' : 'click'}`, text ? { text } : {});
  }
  try {
    await until('SafariDriver', () =>
      wd('/status').then(
        (s) => s.ready,
        () => false,
      ),
    );
    const { sessionId, capabilities } = await wd('/session', {
      capabilities: { alwaysMatch: { browserName: 'safari' } },
    });
    session = '/session/' + sessionId;
    assert.equal(capabilities.browserName.toLowerCase(), 'safari');
    console.log('Driver', capabilities.browserName, capabilities.browserVersion, capabilities.platformName);

    const cwd = resolve('server');
    const args = ['bin/server.dart', '--data-dir', join(dir, 'library')];
    // Keep the disposable password out of both process arguments and errors.
    const init = spawnSync('dart', [...args, 'init-auth'], { cwd, encoding: 'utf8', timeout: 90000 });
    const password = init.stdout?.match(/Generated password .*: ([A-Za-z0-9_-]{32})\s*$/)?.[1];
    if (init.status !== 0 || !password) throw Error('Could not initialize the temporary Safari library');
    const apiPort = await freePort();
    server = child('dart', [...args, 'serve', '--host', host, '--port', String(apiPort)], cwd);
    const target = `http://${host}:${apiPort}`;
    await until(
      'temporary library',
      () =>
        fetch(target + '/api/health').then(
          (r) => r.ok,
          () => false,
        ),
      120000,
    );
    dev = await vite({
      root: resolve('web_client'),
      logLevel: 'error',
      server: { host, port: 0, hmr: false, proxy: { '/api': { target, changeOrigin: false } } },
      plugins: [
        {
          name: 'disconnect-test-library',
          configureServer(v) {
            // A separate control page isolates driver input, iframe retargeting
            // and sandbox policy before loading the real app.
            v.middlewares.use('/safari-input.html', (_req, res) => {
              const text = '<span style="font-size:24px">渡口潮声</span>';
              res.setHeader('Content-Type', 'text/html; charset=utf-8');
              res.end(`<!doctype html><style>iframe {display:block;border:0;height:60px}</style>
                ${text}<iframe srcdoc='${text}'></iframe>
                <iframe sandbox="allow-same-origin" srcdoc='${text}'></iframe>`);
            });
            // SafariDriver has no network emulation command. Drop actual requests
            // to the disposable API, without replacing fetch or the client queue.
            v.middlewares.use('/api', (req, res, next) => {
              if (!offline) return next();
              if (req.url.endsWith('/progress')) interrupted++;
              req.socket.destroy();
            });
          },
        },
      ],
    });
    await dev.listen();
    const base = `http://${host}:${dev.httpServer.address().port}`;
    await go(base + '/safari-input.html');
    for (const [index, layer] of ['top', 'iframe', 'sandbox'].entries()) {
      const points = await run(async (index) => {
        const child = document.querySelectorAll('iframe')[index - 1];
        const d = child?.contentDocument ?? document;
        await d.fonts.ready;
        const rect = d.querySelector('span').getBoundingClientRect();
        const { left, top } = child?.getBoundingClientRect() ?? { left: 0, top: 0 };
        const events = (window.__anxInput = []);
        for (const type of ['pointerdown', 'mousedown', 'selectionchange', 'pointerup', 'mouseup', 'click'])
          d.addEventListener(type, (e) => events.push([type, e.isTrusted]), true);
        return {
          left: Math.round(left + rect.left + 2),
          right: Math.round(left + rect.right - 2),
          y: Math.round(top + rect.top + rect.height / 2),
        };
      }, index);
      await drag(points);
      console.log(
        'WebDriver control',
        layer,
        JSON.stringify(
          await run((index) => {
            const d = document.querySelectorAll('iframe')[index - 1]?.contentDocument ?? document;
            return {
              webdriver: navigator.webdriver,
              focus: d.hasFocus(),
              selected: d.getSelection().toString(),
              events: window.__anxInput,
            };
          }, index),
        ),
      );
    }
    await go(base);
    console.log('Browser', await run(() => navigator.userAgent));
    await input('input[type=password]', password).catch(() => {
      throw Error('Safari could not enter the temporary library password');
    });
    await input('button[type=submit]');
    // Login reloads the document. Poll the driver across that navigation.
    await find('nav[aria-label="主导航"]');
    authenticated = true;
    const upload = (bytes, name, type) =>
      run(
        async (data, name, type) => {
          const { api } = await import('/src/api/client.ts');
          const file = new File([Uint8Array.from(atob(data), (c) => c.charCodeAt(0))], name, { type });
          return (await api.importBookFile(file)).bookKey;
        },
        bytes.toString('base64'),
        name,
        type,
      );
    const key = await upload(
      makeEpub('渡口潮声。夕阳映着木船，船头站着一只白鹭。海风吹过，远处的灯塔亮了。'),
      'Progress.epub',
      'application/epub+zip',
    );
    const cbz = await upload(comic(), '画册.cbz', 'application/zip');
    await go(base);
    await input('[aria-label="打开Progress"]');
    const location = () =>
      run(() => {
        const view = document.querySelector('iframe')?.contentWindow.reader?.view;
        if (view?.renderer?.getContents().some((c) => c.doc.body.innerText.includes('渡口潮声')))
          return view.lastLocation?.cfi;
      });
    // A visible CFI can precede onLoadEnd and the reader's event listeners.
    await find('[title="并排阅读"]:enabled');
    const before = await until('Chinese EPUB', location);
    // Measure the text only. Let Safari focus the nested chapter, create
    // the selection and deliver the mouse release to Foliate itself.
    const { left, right, y, cfi } = await until('visible first passage', () =>
      run(async () => {
        const frame = document.querySelector('iframe');
        const view = frame.contentWindow.reader.view;
        const { doc, index } = view.renderer.getContents()[0];
        await doc.fonts.ready;
        const text = doc.querySelector('p').firstChild;
        const start = text.data.indexOf('渡口潮声');
        const range = doc.createRange();
        range.setStart(text, start);
        range.setEnd(text, start + 4);
        const rect = range.getBoundingClientRect();
        const chapter = doc.defaultView.frameElement.getBoundingClientRect();
        const outer = frame.getBoundingClientRect();
        const x = outer.left + chapter.left;
        const y = Math.round(outer.top + chapter.top + rect.top + rect.height / 2);
        // Keep both ends just inside their glyphs, away from caret boundaries.
        const left = Math.round(x + rect.left + 2);
        const right = Math.round(x + rect.right - 2);
        if (right > left && document.elementFromPoint(left, y) === frame)
          return { left, right, y, cfi: view.getCFI(index, range) };
      }),
    );
    // Observe the synthetic book only. Do not invoke reader callbacks or
    // change the selection. Keep the trace available even if a step times out.
    const traceDrag = (left, right, y) => {
      const outer = document.querySelector('iframe');
      const frame = outer.contentWindow;
      const doc = frame.reader.view.renderer.getContents()[0].doc;
      const frameToken = new URL(frame.location.href).searchParams.get('frameToken');
      const events = (window.__anxSafariTrace = []);
      const trace = (event, detail) => {
        if (events.length >= 100) return;
        const s = doc.getSelection();
        events.push({
          ms: Math.round(performance.now()),
          event,
          detail,
          focus: doc.hasFocus(),
          start: s?.anchorOffset,
          end: s?.focusOffset,
        });
      };
      const chapter = doc.defaultView.frameElement;
      const a = outer.getBoundingClientRect(),
        b = chapter.getBoundingClientRect();
      trace('chapter', {
        webdriver: navigator.webdriver,
        finePointer: frame.matchMedia('(hover: hover) and (pointer: fine)').matches,
        sandbox: chapter.getAttribute('sandbox'),
        top: [a.left, a.top],
        inner: [b.left, b.top],
        hits: [left, right].map((x) => [
          document.elementFromPoint(x, y) === outer,
          frame.document.elementFromPoint(x - a.left, y - a.top)?.tagName,
          doc.elementFromPoint(x - a.left - b.left, y - a.top - b.top)?.tagName,
        ]),
        platform: frame.navigator.platform,
        ready: !!document.querySelector('[title="并排阅读"]:enabled'),
      });
      // Sample actual focus, press and selection independently of the
      // chapter listeners. Keep only changes. Never dispatch input here.
      let previous = '';
      const sample = () => {
        const current = frame.reader.view.renderer.getContents()[0]?.doc;
        const s = current?.getSelection();
        const state = {
          same: current === doc,
          connected: chapter.isConnected,
          outer: document.activeElement === outer,
          inner: frame.document.activeElement.tagName,
          pressed: chapter.matches(':active'),
          viewPressed: frame.reader.view.matches(':active'),
          offsets: [s?.anchorOffset, s?.focusOffset],
        };
        const next = JSON.stringify(state);
        if (next !== previous) trace('state', state);
        previous = next;
      };
      sample();
      const timer = setInterval(sample, 32);
      window.__anxEndDrag = () => {
        clearInterval(timer);
        sample();
      };
      for (const [layer, d] of [
        ['host', document],
        ['reader', frame.document],
        ['chapter', doc],
      ])
        for (const type of [
          'focus',
          'blur',
          'animationstart',
          'pointerdown',
          'mousedown',
          'selectionchange',
          'pointercancel',
          'pointerup',
          'mouseup',
          'click',
          'contextmenu',
        ])
          d.addEventListener(
            type,
            (e) =>
              trace(type, {
                layer,
                trusted: e.isTrusted,
                pointer: e.pointerType,
                target: e.target.tagName,
                animation: e.animationName,
              }),
            true,
          );
      for (const w of [window, frame, doc.defaultView]) {
        w.addEventListener('error', (e) => trace('error', { message: e.message, line: e.lineno }));
        w.addEventListener('unhandledrejection', (e) => trace('rejection', String(e.reason).slice(0, 200)));
      }
      window.addEventListener('message', (e) => {
        const m = e.data;
        if (
          !m?.__anxFoliate ||
          !['onLoadEnd', 'onSelectionEnd', 'onSelectionCleared', 'onClick'].includes(m.name)
        )
          return;
        trace(m.name, {
          source: e.source === frame,
          origin: e.origin === location.origin,
          token: m.frameToken === frameToken,
          textLength: m.data?.text?.length,
          cfi: m.data?.cfi,
        });
      });
      let shown = false;
      new MutationObserver(() => {
        const menu = document.querySelector('[aria-label="选文操作"]');
        if (shown === !!menu) return;
        shown = !!menu;
        trace('menu', { shown, thought: !!menu?.querySelector('[aria-label="写想法"]') });
      }).observe(document.body, { childList: true, subtree: true });
    };
    await run(traceDrag, left, right, y);
    await drag({ left, right, y });
    const selected = await run(() => {
      window.__anxEndDrag();
      const view = document.querySelector('iframe').contentWindow.reader.view;
      return view.renderer.getContents()[0].doc.getSelection().toString();
    });
    console.log('EPUB mouse drag', { left, right, y, selected, cfi });
    assert.ok(cfi?.startsWith('epubcfi('));
    assert.equal(selected, '渡口潮声');
    await input('[aria-label="选文操作"] button[aria-label="写想法"]');
    console.log('EPUB selection trace', JSON.stringify(await run(() => window.__anxSafariTrace)));
    await input('aside form textarea', '渡口的想法');
    await input('[aria-label="发送想法"]:not(:disabled)');
    await until('saved thought', () =>
      run(
        async (key, cfi) => {
          const { api } = await import('/src/api/client.ts');
          const { notes } = await api.listBookNotes(key);
          return (
            notes.length === 1 &&
            notes[0].readerNote === '渡口的想法' &&
            notes[0].content === '渡口潮声' &&
            notes[0].cfi === cfi
          );
        },
        key,
        cfi,
      ),
    );
    await screenshot('01-thought');
    await input('[aria-label="关闭想法面板"]');
    console.log('PASS login, Chinese EPUB and persisted selection note');

    // The thought panel narrows the chapter on desktop. Closing it changes
    // the visible CFI too, but this reflow must not count as our page turn.
    await until('original page after closing the panel', async () => (await location()) === before);
    offline = true;
    await input('[title="下一页 (→)"]');
    const after = await until('new page', async () => {
      const cfi = await location();
      return cfi !== before && cfi;
    });
    console.log('EPUB turn', before, after);
    await until(
      'failed request and queued page',
      () =>
        interrupted &&
        run(
          async (key, cfi) => {
            const { outbox } = await import('/src/api/client.ts');
            return outbox
              .pending()
              .some((p) => p.kind === 'progress' && p.key === key && p.body.lastReadPosition === cfi);
          },
          key,
          after,
        ),
    );
    await screenshot('02-pending');
    await go('about:blank');
    offline = false;
    await go(base + '/read/' + encodeURIComponent(key));
    await until('reopened EPUB', location);
    await until('server receipt and restored page', () =>
      run(
        async (key, cfi) => {
          const { requestJson, outbox } = await import('/src/api/client.ts');
          if (outbox.pending().some((p) => p.key === key && p.kind === 'progress')) return false;
          const saved = await requestJson('/api/books/' + encodeURIComponent(key));
          const w = document.querySelector('iframe').contentWindow;
          return saved.lastReadPosition === cfi && (await w.__anxBookmark([cfi])) === cfi;
        },
        key,
        after,
      ),
    );
    await screenshot('03-restored');
    console.log('PASS interrupted progress queued, reopened, acknowledged and visible', before, after);

    await go(base + '/read/' + encodeURIComponent(cbz));
    const image = (n, width) =>
      until('decoded comic page ' + n, () =>
        run(
          (n, width) => {
            const image = document.querySelector('[data-comic-page="' + n + '"] img');
            return (
              image?.naturalWidth === width &&
              getComputedStyle(image).visibility === 'visible' &&
              document.querySelector('[aria-label="漫画页码进度条"]')?.value === String(n)
            );
          },
          n,
          width,
        ),
      );
    await image(1, 320);
    await input('[title="下一页"]');
    await image(2, 400);
    await until('second page saved', () =>
      run(async (key) => {
        const { requestJson } = await import('/src/api/client.ts');
        return (
          (await requestJson('/api/books/' + encodeURIComponent(key))).lastReadPosition === 'cbz:1:2:2:0'
        );
      }, cbz),
    );
    await wd('/refresh', {});
    await image(2, 400);
    await screenshot('04-comic');
    console.log('PASS CBZ decoded, paged and restored');
  } catch (error) {
    if (authenticated) {
      const trace = await run(() => window.__anxSafariTrace).catch(() => null);
      if (trace) console.log('EPUB failure trace', JSON.stringify(trace));
      await screenshot('failure').catch(() => {});
    }
    throw error;
  } finally {
    if (session) await wd('', undefined, 'DELETE').catch(() => {});
    stop(server);
    await dev?.close();
    await rm(dir, { recursive: true, force: true });
  }
}

if (import.meta.main) {
  assert.equal(process.platform, 'darwin', 'Requires macOS Safari');
  const port = await freePort();
  const driver = child('/usr/bin/safaridriver', ['-p', String(port)]);
  try {
    await checkSafari(port, process.env.EVIDENCE || 'safari-evidence');
  } finally {
    stop(driver);
  }
}

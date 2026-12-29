// Synthetic phone pushes against a disposable loopback library. Run from repository root.
import { spawn, execFileSync } from 'node:child_process';
import { once } from 'node:events';
import { mkdtemp, rm } from 'node:fs/promises';
import { tmpdir } from 'node:os';
import path from 'node:path';
import http from 'node:http';
import assert from 'node:assert/strict';
import { setTimeout as delay } from 'node:timers/promises';
import { createServer } from '../web_client/node_modules/vite/dist/node/index.js';
import { epub } from './cloud_browser_epub_fixture.mjs';
import { readFile } from 'node:fs/promises';
const { chromium, webkit } = await import(process.env.PLAYWRIGHT_CORE || 'playwright-core');
const root = await mkdtemp(path.join(tmpdir(), 'anx-sse-'));
const password = crypto.randomUUID();
const running = new Set();
const host = '127.0.0.1';
const dir = process.env.EVIDENCE;
let vite,
  browser,
  page,
  ready = false;
function dart(...args) {
  const cmd = spawn('dart', ['run', ...args], { cwd: 'server', stdio: 'inherit', detached: true });
  running.add(cmd);
  cmd.once('exit', () => running.delete(cmd));
  return cmd;
}
async function run(...args) {
  assert.equal((await once(dart(...args), 'exit'))[0], 0);
}
async function eventually(fn, attempts = 90) {
  for (let i = 0; i < attempts; i++) {
    if (await fn()) return;
    await delay(200);
  }
  throw Error('Timed out: ' + String(fn));
}
try {
  const socket = http.createServer().listen(0, host);
  await once(socket, 'listening');
  const port = socket.address().port;
  await new Promise((resolve) => socket.close(resolve));
  const target = 'http://' + host + ':' + port;
  const args = ['bin/server.dart', '--data-dir', path.join(root, 'data')];
  const sample = path.join(root, 'sample.pdf');
  await run('test/pdf_fixture.dart', sample);
  await run(...args, 'init-auth', '--password', password);
  dart(...args, 'serve', '--host', host, '--port', String(port));
  await eventually(
    async () =>
      fetch(target + '/api/health')
        .then((r) => r.ok)
        .catch(() => false),
    400,
  );
  ready = true;

  const comic = execFileSync('python3', [
    '-c',
    `
import zipfile,io,sys,zlib,struct
buf=io.BytesIO()
def chunk(t,data):
 return struct.pack('>I',len(data))+t+data+struct.pack('>I',zlib.crc32(t+data))
with zipfile.ZipFile(buf, 'w') as archive:
 for i in range(1,5):
  pixels=(bytes([0])+bytes([i*50,50,100])*180)*280
  png=bytes.fromhex('89504e470d0a1a0a')+chunk(b'IHDR',struct.pack('>IIBBBBB',180,280,8,2,0,0,0))+chunk(b'IDAT',zlib.compress(pixels))+chunk(b'IEND',b'')
  archive.writestr(str(i)+'.png',png)
sys.stdout.buffer.write(buf.getvalue())
`,
  ]);
  const streams = new Set(),
    cursors = [];
  let slowBook = false,
    delayed = 0,
    holdNextStream;
  vite = await createServer({
    root: path.resolve('web_client'),
    cacheDir: path.join(root, 'vite'),
    logLevel: 'error',
    server: { host, port: 0, hmr: false, watch: null, proxy: { '/api': { target } } },
    plugins: [
      {
        name: 'test-sse',
        configureServer(server) {
          server.middlewares.use((req, res, next) => {
            if (req.url.startsWith('/api/events?')) {
              streams.add(res);
              res.on('close', () => streams.delete(res));
              const u = new URL(req.url, target);
              cursors.push([u.searchParams.get('since'), req.headers['last-event-id'] ?? null]);
              if (holdNextStream) {
                const gate = holdNextStream;
                holdNextStream = undefined;
                return gate.then(() => next());
              }
            }
            if (slowBook && req.method === 'GET' && /^\/api\/books\/[^/?]+$/.test(req.url)) {
              delayed++;
              return setTimeout(next, 1800);
            }
            next();
          });
        },
      },
    ],
  });
  await vite.listen();
  const url = vite.resolvedUrls.local[0];
  const wk = process.env.ENGINE === 'webkit';
  browser = await (wk ? webkit : chromium).launch({
    executablePath: process.env.CHROME,
    args: wk
      ? []
      : ['--no-sandbox', '--disable-gpu', '--host-resolver-rules=MAP * ~NOTFOUND, EXCLUDE 127.0.0.1'],
  });
  console.log(wk ? 'WPE WebKit' : 'Chromium', browser.version());
  const context = await browser.newContext({
    viewport: { width: 390, height: 844 },
    reducedMotion: 'reduce',
  });
  page = await context.newPage();
  const errors = [];
  page.on('pageerror', (e) => {
    errors.push(e.message);
    console.error(e.message);
  });
  page.setDefaultTimeout(11000);
  await page.route('**/*', (r) => {
    const u = new URL(r.request().url());
    if (!u.protocol.startsWith('http') || u.origin === new URL(url).origin) return r.continue();
    errors.push('external request');
    return r.abort();
  });
  // Observe the browser's real EventSource without replacing or injecting any frames.
  await page.addInitScript(() => {
    window.framesSeen = [];
    window.EventSource = class extends EventSource {
      constructor(...args) {
        super(...args);
        for (const name of ['ready', 'sync', 'error'])
          this.addEventListener(name, (e) => {
            window.framesSeen.push([
              name,
              e.data ? (JSON.parse(e.data).seq ?? JSON.parse(e.data).latestSeq) : null,
            ]);
          });
      }
    };
  });
  const headers = { 'content-type': 'application/json' };
  const device = async (route, init = {}) => {
    const r = await fetch(target + '/api/' + route, { ...init, headers: { ...headers, ...init.headers } });
    assert(r.ok, 'HTTP ' + r.status + ' ' + route + ' ' + (!r.ok ? await r.text() : ''));
    return r.json();
  };
  const phone = await device('auth/login', {
    method: 'POST',
    body: JSON.stringify({ mode: 'device', platform: 'android', deviceName: 'Test Phone', password }),
  });
  Object.assign(headers, {
    authorization: 'Bearer ' + phone.token,
    'x-anx-library': phone.libraryId,
    'x-anx-generation': phone.generation,
  });
  const upload = (name, body, type) =>
    device('books/import', { method: 'POST', headers: { 'x-filename': name, 'content-type': type }, body });
  const book = await upload('sse.epub', epub, 'application/epub+zip');
  const pdf = await upload('sse.pdf', await readFile(sample), 'application/pdf');
  const cbz = await upload('sse.cbz', comic, 'application/zip');
  const endpoint = (b) => 'books/' + encodeURIComponent(b.bookKey);
  const remote = (b = book) => device(endpoint(b));
  const open = async (b) => {
    await page.goto(url + 'read/' + encodeURIComponent(b.bookKey));
    await page.waitForFunction(() => window.framesSeen.some((e) => e[0] === 'ready'));
    if (b === book)
      await page.waitForFunction(
        () => document.querySelector('iframe')?.contentWindow.reader?.view?.lastLocation?.cfi,
      );
    if (b === pdf) await page.locator('[data-pdf-page="1"] canvas').waitFor();
    if (b === cbz) await page.locator('[data-comic-page="1"] img').waitFor();
    await delay(350);
  };
  await page.goto(url);
  const login = page.locator('input[type=password]');
  await login.fill(password);
  await login.press('Enter');
  await page.locator('.anx-home').waitFor();
  const me = await page.evaluate(async () => (await import('/src/api/client.ts')).api.me());
  await open(book);
  const pos = () =>
    page.evaluate(() => document.querySelector('iframe').contentWindow.reader.view.lastLocation.cfi);
  const initial = await pos();
  const far = initial.replace('/6/2!', '/6/4!');
  assert.notEqual(far, initial);
  const button = (name) => page.getByRole('button', { name, exact: true });
  const warning = page.locator('[data-reading-alert="warning"]');
  async function choose(side) {
    await warning.click();
    await page.getByRole('button', { name: side === 'local' ? /使用当前页面位置/ : /使用云端位置/ }).click();
    await page.getByRole('dialog', { name: '同步详情' }).waitFor({ state: 'hidden' });
  }
  const pending = () =>
    page.evaluate(async () =>
      (await import('/src/api/client.ts')).outbox
        .pending()
        .filter((x) => x.kind === 'progress')
        .map((x) => [x.body.lastReadPosition, !!x.conflict]),
    );
  const frames = () => page.evaluate(() => window.framesSeen);
  const push = async (b, cfi, percentage) => {
    const current = await remote(b);
    const now = Date.now();
    const body = JSON.stringify({
      idempotencyKey: crypto.randomUUID(),
      books: [
        {
          ...current,
          baseProgressHlc: current.progressHlc,
          progressHlc: String(now).padStart(15, '0') + '-0000-' + phone.deviceId,
          lastReadPosition: cfi,
          readingPercentage: percentage,
          progressUpdateTimeIso: new Date(now).toISOString(),
        },
      ],
    });
    const start = performance.now();
    const result = await device('sync/push', { method: 'POST', body });
    assert.equal(result.changedBooks, 1, JSON.stringify(result));
    return { start, seq: result.appliedSeq };
  };
  async function measure(b, cfi, pct) {
    const { start, seq } = await push(b, cfi, pct);
    await page.waitForFunction(async ([key, pct]) => {
      const row = (await import('/src/api/client.ts')).outbox.pending().find((item) => item.key === key && item.conflict);
      return row?.conflict.readingPercentage === pct;
    }, [b.bookKey, pct]);
    await warning.waitFor();
    assert.equal(await page.getByText(/条待同步|立即跳转|保留当前位置|收到来自/).count(), 0);
    const ms = Math.ceil(performance.now() - start);
    console.log(b.format, 'seq', seq, 'elapsedMs', ms);
    assert(ms <= 1000);
    return ms;
  }
  const times = [];
  for (let i = 0; i < 10; i++) {
    const ms = await measure(book, far, (61 + i) / 100);
    times.push(ms);
    assert.equal(await pos(), initial);
    if (i === 9 && dir) await page.screenshot({ path: path.join(dir, 'epub.png') });
  }
  times.sort((a, b) => a - b);
  console.log(
    'PASS 10 distinct commits, min / median / p90 / max (ms)',
    times[0],
    (times[4] + times[5]) / 2,
    times[8],
    times[9],
  );
  await choose('local');
  await eventually(async () => (await pos()) === initial && (await remote()).lastReadPosition === initial);
  console.log('PASS EPUB keeps position through repeated updates, explicit choice commits it');
  await measure(book, far, 0.72);
  // The direct device GET can observe the server transaction before the
  // browser has received its acknowledgement. Check both ends of this write.
  const acknowledged = page.waitForResponse(
    (r) => r.request().method() === 'PATCH' && new URL(r.url()).pathname === '/api/' + endpoint(book) + '/progress',
  );
  await choose('local');
  assert.equal((await acknowledged).ok(), true);
  await eventually(async () => (await remote()).lastReadPosition === initial);
  await eventually(async () => (await pending()).length === 0, 5);
  assert.deepEqual(await pending(), []);
  console.log('PASS keep current');
  await open(book);
  const cursor = cursors.length;
  assert.equal(streams.size, 1);
  await context.setOffline(true);
  for (const res of streams) res.destroy();
  await page.waitForFunction(() => !navigator.onLine);
  const missed = await push(book, far, 0.73);
  await delay(350);
  assert.equal(await button('跳转').count(), 0);
  const resumed = performance.now();
  await context.setOffline(false);
  await eventually(async () => cursors.length > cursor);
  console.log('reconnect', cursors.slice(-2), 'frames', await frames(), 'expect', missed.seq);
  const restored = async (position) => {
    await page.waitForFunction(
      async (location) => {
        const w = document.querySelector('iframe')?.contentWindow;
        const active = w?.reader?.view?.lastLocation?.cfi;
        return !!active && active.split('!')[0] === location.split('!')[0] &&
          (await w.__anxBookmark([location])) === location;
      },
      position,
    );
    assert.deepEqual(await pending(), []);
    assert.equal((await remote()).lastReadPosition, position);
  };
  await restored(far);
  console.log('PASS disconnect before first sync, fresh cloud position after online (ms)',
    Math.ceil(performance.now() - resumed));
  await push(book, initial, 0.05);
  await choose('cloud');
  await restored(initial);
  slowBook = true;
  await measure(book, far, 0.74);
  await choose('local');
  await delay(400);
  console.log('delayed GET count', delayed, 'pending after keep', await pending());
  assert.equal(delayed, 0, 'complete reading deltas require no extra book GET');
  assert.deepEqual(await pending(), []);
  await eventually(async () => (await remote()).lastReadPosition === initial);
  slowBook = false;
  console.log('PASS keep without a redundant book GET');
  await open(book);
  await context.setOffline(true);
  for (const stream of streams) stream.destroy();
  await page.waitForFunction(() => !navigator.onLine);
  await push(book, far, 0.75);
  const writeTime = () =>
    device(endpoint(pdf) + '/reading-time', {
      method: 'POST',
      body: JSON.stringify({ idempotencyKey: crypto.randomUUID(), deltaSeconds: 2 }),
    });
  for (let i = 0; i < 101; i++) await writeTime();
  const newest = await push(book, far, 0.89);
  await writeTime();
  assert.equal(await button('跳转').count(), 0);
  // Hold EventSource until the new book GET is definitely rendered. A
  // second phone change in this gap must be replayed from the login cursor.
  const cursorCount = cursors.length;
  let release, between;
  holdNextStream = new Promise((resolve) => { release = resolve; });
  try {
    await context.setOffline(false);
    await eventually(() => cursors.length > cursorCount);
    await restored(far);
    assert.equal((await remote()).readingPercentage, 0.89);
    between = await push(book, initial, 0.05);
    const [since] = cursors.at(-1);
    assert(since !== null && Number(since) < between.seq);
    console.log('Reconnected GET rendered, phone wrote seq', between.seq, 'before SSE ready, since', since);
  } finally {
    release();
  }
  await page.waitForFunction(
    (seq) => window.framesSeen.some(([type, at]) => type === 'sync' && at >= seq),
    between.seq,
  );
  await choose('cloud');
  await restored(initial);
  console.log('PASS long gap with unrelated events, latest seq', newest.seq, 'and change before SSE ready');
  await page.waitForFunction(() => window.framesSeen.some((e) => e[0] === 'ready'));
  await measure(book, far, 0.88);
  await push(book, initial, 0.05);
  await warning.waitFor({ state: 'hidden', timeout: 3000 });
  await device(endpoint(book), {
    method: 'PATCH',
    body: JSON.stringify({ title: 'Renamed for progress test' }),
  });
  await delay(350);
  assert.equal(await button('跳转').count(), 0);
  console.log('PASS stale progress dismissed on return, metadata only never prompts');
  for (const b of [pdf, cbz]) {
    await open(b);
    const cfi = b === pdf ? 'epubcfi(/6/4)' : 'cbz:1:4:4:220000';
    const canvas = page.locator('[data-pdf-page="1"] canvas').first();
    const before = b === pdf ? await canvas.boundingBox() : undefined;
    await measure(b, cfi, b === pdf ? 2 / 3 : 1);
    if (before) {
      await delay(120);
      assert.deepEqual(await canvas.boundingBox(), before);
    }
    await choose('cloud');
    await page.locator(b === pdf ? '[data-pdf-page="2"] canvas' : '[data-comic-page="4"] img').waitFor();
    assert.equal((await remote(b)).lastReadPosition, cfi);
    assert.deepEqual(await pending(), []);
    console.log('PASS', b.format, 'explicit cloud selection, no echo');
  }
  await open(book);
  await device(endpoint(book), { method: 'DELETE' });
  await page.getByText('这本书已移至回收站。').waitFor();
  await device(endpoint(book) + '/restore', { method: 'POST' });
  await page.waitForFunction(
    () => document.querySelector('iframe')?.contentWindow.reader?.view?.lastLocation?.cfi,
  );
  console.log('PASS remote deletion and restore');
  const revoked = await device('devices/' + encodeURIComponent(me.deviceId), { method: 'DELETE' });
  assert.equal(revoked.revokedDeviceId, me.deviceId);
  const afterRevoke = await push(book, far, 0.81);
  await login.waitFor();
  assert.equal(await button('跳转').count(), 0);
  assert(!(await frames()).some(([type, seq]) => type === 'sync' && seq === afterRevoke.seq));
  console.log('PASS revoked session does not get new event, reader returns to login');
  assert.deepEqual(errors, []);
} catch (error) {
  if (page) console.log('frames', await page.evaluate(() => window.framesSeen).catch(() => []));
  if (page)
    console.error(
      await page
        .locator('body')
        .innerText()
        .catch(() => ''),
    );
  if (page && dir) await page.screenshot({ path: path.join(dir, 'failure.png') }).catch(() => {});
  throw error;
} finally {
  await browser?.close();
  await vite?.close();
  const stopped = await Promise.all(
    [...running].map(async (cmd) => {
      const exit = once(cmd, 'exit');
      process.kill(-cmd.pid, 'SIGTERM');
      return await exit;
    }),
  );
  await rm(root, { recursive: true, force: true });
  if (ready) {
    assert.deepEqual(stopped, [[0, null]]);
    console.log('PASS temporary server exited cleanly');
  }
}

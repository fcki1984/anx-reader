// Run from the repository root with CHROME and PLAYWRIGHT_CORE set to local
// binaries/modules. Imports a synthetic CID PDF into an ephemeral loopback hub.
import { spawn, execFileSync } from 'node:child_process';
import { once } from 'node:events';
import { mkdtemp, rm } from 'node:fs/promises';
import { tmpdir } from 'node:os';
import path from 'node:path';
import http from 'node:http';
import assert from 'node:assert/strict';
import { setTimeout as delay } from 'node:timers/promises';
import { createServer } from '../web_client/node_modules/vite/dist/node/index.js';
const { chromium, webkit } = await import(process.env.PLAYWRIGHT_CORE || 'playwright-core');
const wk = process.env.ENGINE === 'webkit';
const root = await mkdtemp(path.join(tmpdir(), 'anx-progress-'));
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
  vite = await createServer({
    root: path.resolve('web_client'),
    cacheDir: path.join(root, 'vite'),
    logLevel: 'error',
    server: { host, port: 0, hmr: false, watch: null, proxy: { '/api': { target } } },
  });
  await vite.listen();
  browser = await (wk ? webkit : chromium).launch({
    executablePath: process.env.CHROME,
    headless: true,
    args: wk ? [] : [
      '--no-sandbox',
      '--disable-dev-shm-usage',
      '--disable-gpu',
      '--host-resolver-rules=MAP * ~NOTFOUND, EXCLUDE 127.0.0.1',
    ],
  });
  console.log(wk ? 'WebKit' : 'Chromium', browser.version());
  const context = await browser.newContext({ viewport: { width: 390, height: 844 } });
  page = await context.newPage();
  page.setDefaultTimeout(12000);
  const errors = [];
  page.on('pageerror', (e) => {
    errors.push(e.message);
    console.error(String(e));
  });
  const jump = async (n, tab = page) => {
    const input = tab.getByLabel('跳转页码');
    await input.fill(String(n));
    await input.press('Enter');
    await tab.locator('[data-pdf-page="' + n + '"] canvas').waitFor();
  };
  await page.context().route('**/file/**', (route) => route.continue());
  await page.goto(vite.resolvedUrls.local[0]);
  const input = page.locator('input[type=password]');
  await input.fill(password);
  await input.press('Enter');
  await page.waitForSelector('input[type=file]', { state: 'attached' });
  await page.locator('input[type=file]').first().setInputFiles(sample);
  await page.getByText('sample', { exact: true }).first().waitFor();
  const key = await page.evaluate(async () => {
    const { api } = await import('/src/api/client.ts');
    return (await api.listBooks()).books.find((b) => b.title === 'sample').bookKey;
  });
  const reader = vite.resolvedUrls.local[0] + 'read/' + encodeURIComponent(key);
  await page.goto(reader);
  await page.locator('[data-pdf-page="1"] canvas').waitFor();
  const tab = await page.context().newPage();
  tab.setDefaultTimeout(12000);
  tab.on('pageerror', (e) => errors.push(e.message));
  await tab.goto(reader);
  await tab.locator('[data-pdf-page="1"] canvas').waitFor();
  const writes = [];
  for (const p of [page, tab])
    p.on('request', (req) => {
      if (req.url().endsWith('/progress')) writes.push(req.postDataJSON());
    });
  const locate = (n) => 'epubcfi(/6/' + n * 2 + ')';
  const cloud = (k = key) =>
    page.evaluate(
      async (k) => (await import('/src/api/client.ts')).requestJson('/api/books/' + encodeURIComponent(k)),
      k,
    );
  const remote = (pos, k = key) =>
    page.evaluate(
      async ([k, pos]) => {
        const { requestJson } = await import('/src/api/client.ts');
        return await requestJson('/api/books/' + encodeURIComponent(k) + '/progress', {
          method: 'PATCH',
          body: JSON.stringify({ lastReadPosition: pos, readingPercentage: 0.9 }),
        });
      },
      [k, pos],
    );
  const pending = () =>
    page.evaluate(async () =>
      (await import('/src/api/client.ts')).outbox.pending().filter((r) => r.kind === 'progress'),
    );
  const button = (p, name) => p.getByRole('button', { name, exact: true });
  const leave = (p) => p.evaluate(() => window.dispatchEvent(new Event('pagehide')));
  await jump(2);
  const warning = (p) => p.locator('[data-reading-alert="warning"]');
  await warning(tab).waitFor();
  assert.equal(await button(page, '立即跳转').count(), 0);
  assert.equal((await cloud()).lastReadPosition, locate(2));
  await jump(3, tab);
  await leave(tab);
  await delay(800);
  assert.equal(writes.length, 1);
  assert.equal((await pending())[0].body.lastReadPosition, locate(3));
  assert.equal((await pending())[0].conflict.lastReadPosition, locate(2));
  await warning(tab).click();
  await tab.getByRole('button', { name: /使用本地位置/ }).click();
  await eventually(async () => (await cloud()).lastReadPosition === locate(3));
  await tab.close();
  await eventually(async () => (await pending())[0]?.conflict?.lastReadPosition === locate(3));
  await warning(page).click();
  await page.getByRole('button', { name: /使用本地位置/ }).click();
  await eventually(async () => (await cloud()).lastReadPosition === locate(2) && !(await pending()).length);
  console.log('PASS same login PDF retains both positions through pagehide and further turns');
  // Simulate an interrupted write without taking the server itself offline.
  await page.route('**/progress', (route) => route.abort());
  await jump(1);
  await eventually(async () => (await pending())[0]?.body.lastReadPosition === locate(1));
  assert.equal((await pending())[0].body.baseProgressHlc, (await cloud()).progressHlc);
  await page.unroute('**/progress');
  await remote(locate(3));
  await page.reload();
  const status = page.getByRole('button', { name: /有修改需核对/ });
  await status.click();
  const choose = page.getByRole('button', { name: /使用本地位置/ });
  await choose.waitFor();
  if (dir) await page.screenshot({ path: path.join(dir, 'conflict.png') });
  assert.equal((await pending())[0].conflict.lastReadPosition, locate(3));
  const seconds = (await cloud()).totalReadingSeconds;
  await page.evaluate(async (key) => {
    const { api, outbox } = await import('/src/api/client.ts');
    await api.addReadingTime(key, { deltaSeconds: 8, date: '2026-03-01' });
    await outbox.flush();
    await outbox.retry();
  }, key);
  assert.equal((await cloud()).totalReadingSeconds, seconds + 8);
  let release;
  const blocked = new Promise((resolve) => {
    release = resolve;
  });
  await page.route('**/block/**', async (route) => {
    await blocked;
    await route.continue();
  });
  await page.reload();
  await page.getByText('正在打开 PDF…').waitFor();
  await status.click();
  await choose.click();
  await eventually(async () => !(await pending()).length);
  release();
  await page.locator('[data-pdf-page="1"] canvas').waitFor();
  await page.unroute('**/block/**');
  assert.equal((await cloud()).lastReadPosition, locate(1));
  assert.deepEqual(await pending(), []);
  console.log(
    'PASS delayed local vs newer cloud, conflict survives two reloads, time exactly once, choose local',
  );
  await page.route('**/progress', (route) => route.abort());
  await jump(2);
  await eventually(async () => (await pending())[0]?.body.lastReadPosition === locate(2));
  await page.unroute('**/progress');
  await remote(locate(3));
  await page.evaluate(async () => (await import('/src/api/client.ts')).outbox.retry());
  await status.click();
  const before = writes.length;
  await page.getByRole('button', { name: /使用云端位置/ }).click();
  await page.locator('[data-pdf-page="3"] canvas').waitFor();
  await leave(page);
  await delay(800);
  assert.deepEqual(await pending(), []);
  assert.equal(writes.length, before);
  console.log('PASS choose latest cloud without writing it back');
  for (const value of ['not-a-position', locate(200)]) {
    await remote(value);
    await page.reload();
    await page.locator('[data-pdf-page="3"] canvas').waitFor();
    await delay(800);
    await leave(page);
    assert.equal((await cloud()).lastReadPosition, value);
  }
  await jump(2);
  await eventually(async () => (await cloud()).lastReadPosition === locate(2));
  await page.goto(reader + '?cfi=' + encodeURIComponent(locate(100)));
  await page.locator('[data-pdf-page="2"] canvas').waitFor();
  await leave(page);
  await delay(800);
  assert.equal((await cloud()).lastReadPosition, locate(2));
  console.log('PASS invalid and out-of-range PDF positions protected until user navigation');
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
  const comicKey = await page.evaluate(
    async (bytes) => {
      const { api } = await import('/src/api/client.ts');
      return (await api.importBookFile(new File([new Uint8Array(bytes)], 'comic.cbz'))).bookKey;
    },
    [...comic],
  );
  await page.goto(vite.resolvedUrls.local[0] + 'read/' + encodeURIComponent(comicKey));
  await page.getByTitle('下一页').click();
  await eventually(async () => (await cloud(comicKey)).lastReadPosition === 'cbz:1:2:4:0');
  await remote('cbz:1:4:4:220000', comicKey);
  await warning(page).waitFor();
  await page.getByTitle('下一页').click();
  await leave(page);
  await delay(400);
  assert.equal((await cloud(comicKey)).lastReadPosition, 'cbz:1:4:4:220000');
  assert.equal((await pending())[0].body.lastReadPosition, 'cbz:1:3:4:0');
  await warning(page).click();
  await page.getByRole('button', { name: /使用云端位置/ }).click();
  await page.locator('[data-comic-page="4"]').waitFor();
  await delay(400);
  assert.equal((await cloud(comicKey)).lastReadPosition, 'cbz:1:4:4:220000');
  assert.deepEqual(await pending(), []);
  console.log('PASS comic hold, pagehide and explicit selection of exact cloud fraction');
  assert.deepEqual(errors, []);
} catch (error) {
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

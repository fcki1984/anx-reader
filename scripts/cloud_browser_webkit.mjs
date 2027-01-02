// node scripts/cloud_browser_webkit.mjs <extracted /app directory>
// The only data directory, origin, accounts and browser profiles are created here.
import assert from 'node:assert/strict';
import { spawn, spawnSync } from 'node:child_process';
import { createHash } from 'node:crypto';
import { once } from 'node:events';
import { mkdir, mkdtemp, readFile, rm, writeFile } from 'node:fs/promises';
import { tmpdir } from 'node:os';
import { join, resolve } from 'node:path';
import { createInterface } from 'node:readline';
import { setTimeout as delay } from 'node:timers/promises';
import { pdfTool } from './cloud_browser_pdf_tools.mjs';
import { makePdf } from './cloud_browser_pdf_fixture.mjs';
import {
  crossing,
  dragChapter,
  comic,
  readingLocation,
  passage,
  comicVisible,
  until,
} from './cloud_browser_reader_fixture.mjs';

assert.equal(
  process.argv.length,
  3,
  'Usage: node scripts/cloud_browser_webkit.mjs <extracted /app directory>',
);
const { webkit, chromium } = await import(process.env.PLAYWRIGHT || 'playwright-core');
const useChrome = process.env.ENGINE === 'chromium';
const app = resolve(process.argv[2]);
const binary = join(app, 'anx_cloud_server');
const evidence = process.env.EVIDENCE;
if (evidence) await mkdir(evidence, { recursive: true });
for (const name of [
  'anx_cloud_server',
  'web/index.html',
  'web/reader-frame.html',
  'foliate-js/src/book.js',
]) {
  console.log(
    'SHA256',
    name,
    createHash('sha256')
      .update(await readFile(join(app, name)))
      .digest('hex'),
  );
}
const dir = await mkdtemp(join(tmpdir(), 'anx-webkit-'));
// Playwright can leave a profile behind if its executable fails to launch.
process.env.TMPDIR = dir;
const env = Object.fromEntries(Object.entries(process.env).filter(([k]) => !k.startsWith('ANX_')));
const data = ['--data-dir', join(dir, 'library')];
const cli = (...args) => {
  const r = spawnSync(binary, [...data, ...args], { env, cwd: dir, encoding: 'utf8', timeout: 60000 });
  if (r.error) throw r.error;
  if (r.status !== 0) throw Error('Temporary CLI failed: ' + args[0] + ' ' + r.stderr);
  return r.stdout;
};
async function add(name, bytes) {
  const path = join(dir, name);
  await writeFile(path, bytes);
  const added = JSON.parse(cli('import-file', '--file', path));
  assert(added.ok && added.added && added.bookKey && !added.deleted);
  return encodeURIComponent(added.bookKey);
}
let browser,
  server,
  closed,
  page,
  offline = false,
  interrupted,
  authenticated = false;
const shot = async (name) => {
  if (evidence) await page.screenshot({ path: join(evidence, name + '.png') });
};
try {
  const password = cli('init-auth').match(/Generated password .*: ([A-Za-z0-9_-]{32})\s*$/)?.[1];
  assert(password, 'No temporary library password');
  const key = await add('Progress.epub', crossing());
  const cbz = await add('画册.cbz', comic());
  const pdf = await add('OnDemand.pdf', makePdf());
  server = spawn(
    binary,
    [
      ...data,
      'serve',
      '--host',
      '127.0.0.1',
      '--port',
      '0',
      '--web-dir',
      join(app, 'web'),
      '--foliate-dir',
      join(app, 'foliate-js'),
    ],
    { cwd: dir, env, stdio: ['ignore', 'pipe', 'inherit'] },
  );
  closed = once(server, 'close');
  const timeout = setTimeout(() => server.kill('SIGKILL'), 30000);
  const [line] = await Promise.race([
    once(createInterface({ input: server.stdout }), 'line'),
    closed.then(() => ['']),
  ]).finally(() => clearTimeout(timeout));
  const base = line.match(/listening on (http:\/\/127\.0\.0\.1:\d+) /)?.[1];
  assert(base, 'No temporary loopback server');
  browser = await (useChrome ? chromium : webkit).launch({
    executablePath: useChrome ? process.env.CHROME : process.env.WEBKIT,
  });
  console.log(useChrome ? 'Chromium' : 'WebKit', browser.version(), process.platform, 'AOT loopback');
  // This fallback lives outside the JS and CSS it protects. Exercise the
  // actual hashed entry files, including a failed stylesheet with working JS.
  for (const blocked of [['js'], ['css'], ['js', 'css']]) {
    const startup = await browser.newContext({ baseURL: base, serviceWorkers: 'block' });
    const aborted = new Set();
    let recover = false;
    let checks = 0;
    await startup.route('**/*', (route) => {
      const { origin, pathname } = new URL(route.request().url());
      if (origin !== base) return route.abort();
      const ext = pathname.match(/^\/assets\/(?:index|style)-[^/]+\.(js|css)$/)?.[1];
      if (!recover && blocked.includes(ext)) {
        aborted.add(ext);
        return route.abort('connectionreset');
      }
      if (pathname === '/api/auth/me') checks++;
      return route.continue();
    });
    const entry = await startup.newPage();
    await entry.goto('/');
    await entry.locator('#anx-boot-failed').waitFor();
    assert.deepEqual(aborted, new Set(blocked));
    assert.equal(checks, 0, 'Unstyled or broken entry must not query private data');
    recover = true;
    await entry.getByRole('button', { name: '重新加载', exact: true }).click();
    await entry.locator('#cloud-password').waitFor();
    assert.equal(checks, 1);
    await startup.close();
  }
  console.log('PASS broken entry JS, CSS and both show a working reload button');
  const book = '/api/books/' + key;
  const read = '/read/' + key;
  let headers;
  async function get(url) {
    const response = await page.request.get(url, { headers, maxRedirects: 0 });
    assert.equal(response.status(), 200, url);
    return response.json();
  }
  async function login() {
    authenticated = false;
    const context = await browser.newContext({
      baseURL: base,
      viewport: { width: 1324, height: 968 },
      serviceWorkers: 'block',
    });
    await context.route('**/*', (route) => {
      const url = new URL(route.request().url());
      if (url.origin !== base) return route.abort();
      if (offline && url.pathname.startsWith('/api/')) {
        if (url.pathname === book + '/progress' && route.request().method() === 'PATCH') {
          interrupted = route.request().postDataJSON().lastReadPosition;
        }
        return route.abort('internetdisconnected');
      }
      return route.continue();
    });
    page = await context.newPage();
    await page.goto('/');
    await page
      .locator('#cloud-password')
      .fill(password)
      .catch(() => {
        throw Error('Temporary login failed');
      });
    await page.locator('button[type=submit]').click();
    await page.locator('nav[aria-label="主导航"]').waitFor();
    authenticated = true;
    headers = undefined;
    const { libraryId, generation } = await get('/api/auth/me');
    assert(libraryId && generation);
    headers = { 'X-Anx-Library': libraryId, 'X-Anx-Generation': String(generation) };
  }
  const pending = () =>
    page.evaluate(() => Object.keys(localStorage).filter((key) => key.includes('reading.outbox.v1')));
  const ready = async () => {
    await page.locator('[title="并排阅读"]:enabled').waitFor();
    return until('Chinese EPUB', () => page.evaluate(readingLocation));
  };
  await login();
  await page.locator('[aria-label="打开Progress"]').waitFor();
  const early = await page.evaluate(() => performance.getEntriesByType('resource').map((r) => r.name));
  assert(!early.some((url) => /\/assets\/(StatisticsPage|PdfReaderView|pdf\.worker|NotesPage|AiPage|SettingsPage)/.test(url)));
  const marker = await page.evaluate(() => performance.timeOrigin);
  const failOnce = (name) =>
    page.route('**/assets/' + name + '-*.js', (route) => route.fulfill({ status: 503 }), { times: 1 });
  // A retried import cannot evict a failed static child module on WebKit.
  // Check that each new tab needs only its own JS and can recover in place.
  for (const [chunk, href, title, ready] of [
    ['NotesPage', '/notes', '笔记', page.getByPlaceholder('搜索摘录、想法、书名或章节…')],
    ['AiPage', '/ai', 'AI 会话', page.getByTestId('ai-chat-input')],
    ['SettingsPage', '/settings', '设置', page.locator('nav[aria-label="设置分类"]')],
  ]) {
    const scripts = new Set();
    const record = (request) => {
      const { pathname } = new URL(request.url());
      if (pathname.startsWith('/assets/') && pathname.endsWith('.js')) scripts.add(pathname);
    };
    page.on('request', record);
    await failOnce(chunk);
    await page.locator('nav[aria-label="主导航"] a[href="' + href + '"]').click();
    await page.getByText(title + '加载失败', { exact: false }).waitFor();
    await page.getByRole('button', { name: '重试', exact: true }).click();
    await ready.waitFor();
    page.off('request', record);
    assert.equal(scripts.size, 1, [...scripts].join(', '));
    assert([...scripts][0].startsWith('/assets/' + chunk + '-'));
    assert.equal(await page.evaluate(() => performance.timeOrigin), marker);
  }
  console.log('PASS notes, chat and settings each load one script and recover in place');
  // A working settings script does not imply its styles made it into the
  // production page. The development server injects these styles differently.
  await page.getByRole('button', { name: '高级', exact: true }).click();
  await page.getByRole('button', { name: '日志', exact: true }).click();
  const logs = page.getByRole('region', { name: '云库运行日志' });
  const event = logs.locator('.log-event').first();
  await event.waitFor();
  const checkLogs = async (narrow) => {
    const layout = await event.evaluate((row) => {
      const box = (selector) => row.querySelector(selector).getBoundingClientRect();
      const time = box('time');
      const level = box('b');
      const text = box('span');
      const arrow = box('svg');
      return {
        separated: time.right < level.left && level.right < arrow.left && arrow.top < time.bottom,
        below: text.top >= time.bottom && text.top >= level.bottom,
        inline: level.right < text.left && text.right < arrow.left && text.top < time.bottom,
        fits: row.scrollWidth <= row.clientWidth + 1,
      };
    });
    assert.deepEqual(layout, { separated: true, below: narrow, inline: !narrow, fits: true });
    assert(await logs.getByRole('meter').isVisible(), 'Log capacity bar should be visible');
    await shot(narrow ? 'logs-phone' : 'logs-desktop');
  };
  await checkLogs(false);
  await page.setViewportSize({ width: 320, height: 760 });
  await checkLogs(true);
  await page.setViewportSize({ width: 1324, height: 968 });
  console.log('PASS packaged log controls and rows keep desktop columns and stack on mobile');
  await failOnce('StatisticsPage');
  await page.locator('a[href="/statistics"]').click();
  await page.getByText('阅读统计加载失败', { exact: false }).waitFor();
  await page.getByRole('button', { name: '重试', exact: true }).click();
  await page.getByRole('heading', { name: '阅读统计', exact: true }).waitFor();
  await page.locator('nav[aria-label="主导航"] a[href="/"]').click();
  await failOnce('PdfReaderView');
  await page.locator('[aria-label="打开OnDemand"]').click();
  await page.getByText('PDF 阅读器加载失败', { exact: false }).waitFor();
  await page.getByRole('button', { name: '返回书架', exact: true }).waitFor();
  await page.getByRole('button', { name: '重试', exact: true }).click();
  await page.locator('.anx-pdf-text-layer').filter({ hasText: 'Internal destination' }).first().waitFor();
  assert.equal(new URL(page.url()).pathname, '/read/' + pdf);
  assert.equal(await page.evaluate(() => performance.timeOrigin), marker, 'reloaded instead of retrying');
  await shot('pdf-after-retry');
  // The dev server injects component CSS. Check the actual release layout,
  // including the case where a retry loaded only the PDF JavaScript.
  await pdfTool(page, '识别与校正');
  await page.getByRole('button', { name: '对照校正', exact: true }).click();
  const proof = page.getByRole('dialog', { name: '对照校正' });
  await proof.getByRole('button', { name: '编辑整页', exact: true }).waitFor();
  await proof.locator('canvas').first().waitFor();
  for (const width of [1324, 390, 320]) {
    await page.setViewportSize({ width, height: 844 });
    await until('PDF proof layout ' + width, () => proof.evaluate((el) => {
      const paper = el.querySelector('.pdf-review-paper').getBoundingClientRect();
      const text = el.querySelector('.pdf-review-text').getBoundingClientRect();
      return el.clientWidth >= innerWidth * 0.9 && el.scrollWidth <= el.clientWidth + 1 &&
        paper.width > 200 && text.width > 200 && paper.height > 120 && text.height > 160 &&
        (innerWidth > 760 ? paper.right <= text.left + 1 : paper.bottom <= text.top + 1);
    }));
    await shot('proof-after-retry-' + width);
  }
  await proof.getByRole('button', { name: '返回阅读', exact: true }).click();
  await proof.waitFor({ state: 'detached' });
  await page.getByRole('button', { name: '关闭 PDF 面板', exact: true }).click();
  await page.setViewportSize({ width: 1324, height: 968 });
  console.log('PASS production PDF proof paper and text, side by side and stacked, after retry');
  await page.goBack();
  await page.locator('[aria-label="打开Progress"]').waitFor();
  console.log('PASS shelf skips PDF and statistics, both recover from HTTP 503 without a page reload');
  await page.locator('[aria-label="打开Progress"]').click();
  const before = await ready();
  assert(before.startsWith('epubcfi('));
  console.log('PASS login and rendered Chinese EPUB', before);
  const { left, right, y, cfi } = await until('first passage', () => page.evaluate(passage));
  assert(cfi.startsWith('epubcfi('));
  await dragChapter(page, left, right, y);
  const selected = await page.evaluate(() =>
    document
      .querySelector('iframe')
      .contentWindow.reader.view.renderer.getContents()[0]
      .doc.getSelection()
      .toString(),
  );
  assert.equal(selected, '渡口潮声');
  const write = page.locator('[aria-label="选文操作"] [aria-label="写想法"]');
  await write.waitFor();
  await shot('01-selection');
  await write.click();
  await page.locator('aside form textarea').fill('渡口的想法');
  await page.locator('[aria-label="发送想法"]:not(:disabled)').click();
  const saved = async () => {
    const { notes } = await get(book + '/notes');
    return (
      notes.length === 1 &&
      notes[0].cfi === cfi &&
      notes[0].content === selected &&
      notes[0].readerNote === '渡口的想法'
    );
  };
  await until('one persisted thought', saved);
  await shot('01-thought');
  console.log('PASS real drag and one saved thought', selected, cfi);
  await page.locator('[aria-label="关闭想法面板"]').click();
  await until(
    'original page after closing the panel',
    async () => (await page.evaluate(readingLocation)) === before,
  );
  const confirmed = (await get(book)).lastReadPosition;
  offline = true;
  await page.locator('[title="下一页 (→)"]').click();
  const after = await until('interrupted turn', async () => interrupted && interrupted !== before && interrupted);
  assert.deepEqual(await pending(), []);
  assert.equal((await get(book)).lastReadPosition, confirmed);
  console.log('PATCH interrupted, no durable change in the browser or on the server', after);
  await shot('02-disconnected');
  const context = page.context();
  await page.close();
  offline = false;
  page = await context.newPage();
  const writes = [];
  page.on('request', (r) => {
    if (r.url() === base + book + '/progress' && r.method() === 'PATCH') writes.push(r.postDataJSON());
  });
  await page.goto(read);
  await ready();
  await delay(1800);
  assert.equal(writes.length, 0, 'a fresh page must not retry the interrupted turn');
  assert.equal((await get(book)).lastReadPosition, confirmed);
  await page.locator('[title="下一页 (→)"]').click();
  const visible = () =>
    page.evaluate(
      async (cfi) => (await document.querySelector('iframe').contentWindow.__anxBookmark([cfi])) === cfi,
      after,
    );
  await until(
    'the new user turn was confirmed and the server position is visible',
    async () => (await get(book)).lastReadPosition === after && (await visible()),
  );
  assert.equal(writes.length, 1);
  assert.deepEqual(await pending(), []);
  await shot('03-restored');
  await context.close();
  await login();
  await page.locator('[aria-label="打开Progress"]').click();
  await ready();
  await until('position visible from a fresh login', visible);
  assert(await saved(), 'Reopening must preserve the unique anchored thought');
  await shot('04-fresh-login');
  console.log('PASS interrupted progress discarded, explicit page turn acknowledged and visible after fresh login', after);
  await page.goto('/read/' + cbz);
  await page.waitForFunction(comicVisible, [1, 320]);
  await page.locator('[title="下一页"]').click();
  await page.waitForFunction(comicVisible, [2, 400]);
  await until(
    'comic page 2 saved',
    async () => (await get('/api/books/' + cbz)).lastReadPosition === 'cbz:1:2:2:0',
  );
  await page.reload();
  await page.waitForFunction(comicVisible, [2, 400]);
  await shot('05-comic');
  console.log('PASS CBZ decoded, paged, saved and restored');
  await page.setViewportSize({ width: 390, height: 844 });
  await page.goto('/settings');
  const logout = page.getByRole('button', { name: '退出登录', exact: true });
  // WebKit can paint the header while the initial preferences are still
  // loading. Disconnect only when the logout button is ready for a click.
  await logout.click({ trial: true });
  offline = true;
  await logout.click();
  await page.getByRole('alert').filter({ hasText: '未能确认退出' }).waitFor();
  assert((await get('/api/auth/me')).libraryId, 'Failed logout must leave the session usable');
  await shot('06-logout-offline');
  offline = false;
  await logout.click();
  await page.locator('#cloud-password').waitFor();
  authenticated = false;
  assert.equal((await page.request.get('/api/auth/me', { headers })).status(), 401);
  console.log('PASS narrow settings exposes a failed logout and recovers on explicit retry');
} catch (error) {
  if (authenticated && !page?.isClosed()) await shot('failure').catch(() => {});
  throw error;
} finally {
  await browser?.close().catch(() => {});
  try {
    if (server) {
      server.kill();
      await Promise.race([closed, delay(5000, undefined, { ref: false })]);
      if (server.exitCode === null && server.signalCode === null) server.kill('SIGKILL');
      await closed;
    }
  } finally {
    await rm(dir, { recursive: true, force: true });
  }
}

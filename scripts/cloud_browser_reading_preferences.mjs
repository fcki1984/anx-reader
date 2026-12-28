// Disposable cloud library, shared preferences and real book views in two browser profiles.
import assert from 'node:assert/strict';
import { spawn, execFileSync } from 'node:child_process';
import { mkdir, mkdtemp, readFile, writeFile, rm } from 'node:fs/promises';
import { tmpdir } from 'node:os';
import { join, resolve } from 'node:path';
import { createServer } from 'node:http';
import { once } from 'node:events';
import { setTimeout as delay } from 'node:timers/promises';
import { createServer as viteServer } from '../web_client/node_modules/vite/dist/node/index.js';
import { makeEpub } from './cloud_browser_epub_fixture.mjs';

const playwright = await import(process.env.PLAYWRIGHT || 'playwright-core');
const engine = process.env.ENGINE === 'webkit' ? 'webkit' : 'chromium';
const root = await mkdtemp(join(tmpdir(), 'reader-pages-'));
const host = '127.0.0.1';
const password = crypto.randomUUID();
const cmd = ['bin/server.dart', '--data-dir', join(root, 'new')];
const dart = (...args) =>
  execFileSync('dart', [...cmd, ...args], { cwd: resolve('server'), encoding: 'utf8' });
const out = resolve(process.env.EVIDENCE || root);
const errors = [],
  writes = [],
  images = [];
let server, dev, browser, page;
try {
  await mkdir(out, { recursive: true });
  const bookFile = join(root, 'sample.epub');
  await writeFile(bookFile, makeEpub('Nora', '<h1>标记甲</h1><p>Nora 汉字</p><p>标记乙</p><p>雪花</p>'));
  dart('import-file', '--file', bookFile);
  dart('init-auth', '--password', password);
  const local = createServer();
  local.listen(0, host);
  await once(local, 'listening');
  const port = local.address().port;
  local.close();
  await once(local, 'close');
  server = spawn('dart', [...cmd, 'serve', '--host', host, '--port', String(port)], {
    cwd: resolve('server'),
    stdio: ['ignore', 'ignore', 'inherit'],
  });
  const api = 'http://' + host + ':' + port;
  for (let i = 0; i < 300; i++) {
    if (
      await fetch(api + '/api/health')
        .then((r) => r.ok)
        .catch(() => false)
    )
      break;
    assert.equal(server.exitCode, null);
    await delay(120);
  }
  const headers = { 'content-type': 'application/json' };
  const submit = async (path, body, method = 'POST', extra = {}) => {
    const response = await fetch(api + '/api/' + path, {
      method,
      headers: { ...headers, ...extra },
      body,
    });
    assert(response.ok, path + ' HTTP ' + response.status);
    return response.json();
  };
  const device = await submit(
    'auth/login',
    JSON.stringify({ mode: 'device', platform: 'android', deviceName: 'Sample phone', password }),
  );
  Object.assign(headers, {
    authorization: 'Bearer ' + device.token,
    'x-anx-library': device.libraryId,
    'x-anx-generation': device.generation,
  });
  for (const [kind, name] of [
    ['font', 'SourceHanSerifSC-Regular.otf'],
    ['bgimg', 'bg1.jpg'],
    ['bgimg', 'bg2.jpg'],
  ]) {
    const file = join(kind === 'font' ? 'assets/fonts' : 'assets/images/bgimg', name);
    await submit('assets/' + kind, await readFile(file), 'POST', {
      'content-type': 'application/octet-stream',
      'x-filename': encodeURIComponent(name),
    });
  }
  await submit('preferences/reading', await readFile('scripts/fixtures/reading_preferences.json'), 'PATCH');
  await submit(
    'reading-data/chapters/chapter_sample',
    JSON.stringify({
      data: {
        id: 'chapter_sample',
        name: '合成分章',
        pattern: '^标记',
        samples: ['标记甲'],
        caseSensitive: false,
        multiLine: true,
        isBuiltin: false,
      },
    }),
    'PUT',
  );
  await submit(
    'reading-data/replacements/r1234',
    JSON.stringify({
      data: { find: 'Nora', replacement: '诺拉', book: null, regex: false, translation: false },
    }),
    'PUT',
  );
  console.log('PASS imported synthetic EPUB, shared two images, font and reading preferences');
  dev = await viteServer({
    root: resolve('web_client'),
    cacheDir: join(root, 'vite'),
    logLevel: 'error',
    server: { host, port: 0, proxy: { '/api': { target: api } }, hmr: false, watch: null },
  });
  await dev.listen();
  const url = 'http://' + host + ':' + dev.httpServer.address().port;
  browser = await playwright[engine].launch({
    executablePath: process.env.CHROME,
    args: engine === 'webkit' ? [] : ['--disable-gpu', '--no-sandbox'],
  });
  console.log(engine, browser.version());
  const login = async () => {
    const p = await browser.newPage({ viewport: { width: 980, height: 780 } });
    p.setDefaultTimeout(14000);
    p.on('pageerror', (err) => errors.push(err.message));
    p.on('response', (r) => {
      if (r.url().includes('/api/assets/bgimg/')) images.push([new URL(r.url()).pathname, r.status()]);
    });
    await p.route('**/*', (route) => {
      const r = route.request(),
        u = new URL(r.url());
      if (u.origin !== url && !['data:', 'blob:'].includes(u.protocol)) {
        errors.push('external ' + u.origin);
        return route.abort();
      }
      if (r.method() === 'PATCH' && u.pathname.startsWith('/api/preferences'))
        writes.push(Object.keys(r.postDataJSON()));
      if (/^\/api\/(ai\/chat|translate$|tts\/synthesize)/.test(u.pathname)) {
        errors.push(u.pathname);
        return route.abort();
      }
      return route.continue();
    });
    await p.goto(url);
    await p.locator('input[type=password]').fill(password);
    await p.locator('button[type=submit]').click();
    await p.waitForSelector('input[type=file]', { state: 'attached' });
    return p;
  };
  page = await login();
  const { values, key } = await page.evaluate(async () => {
    const { api, requestJson } = await import('/src/api/client.ts');
    return {
      values: (await requestJson('/api/preferences/values/reading')).values,
      key: (await api.listBooks()).books[0].bookKey,
    };
  });
  console.log('reading fields', Object.keys(values).sort().join(','));
  assert(!('customCSSEnabled' in values));
  assert.equal(values.codeHighlightTheme, 'github');
  assert.match(JSON.parse(values.font).name, /^anxFont_[a-f0-9]{12}$/);
  assert.deepEqual(Object.keys(JSON.parse(values.font)), ['name']);
  assert.match(JSON.parse(values.bgimg).nightPath, /^[a-f0-9]{64}$/);
  const book = url + '/read/' + encodeURIComponent(key);
  await page.goto(book);
  const observe = async (p) =>
    p.evaluate(() => {
      const v = document.querySelector('iframe')?.contentWindow.reader?.view,
        r = v?.renderer;
      const d = r?.getContents()?.[0]?.doc;
      if (!d?.querySelector('p') || !v.lastLocation?.cfi) return {};
      const css = d.defaultView.getComputedStyle(d.querySelector('p'));
      return {
        ink: css.color,
        background: getComputedStyle(document.querySelector('[data-epub-reader]')).backgroundColor,
        font: Array.from(d.fonts).find((f) => f.status === 'loaded')?.family || '',
        weight: css.fontWeight,
        family: css.fontFamily,
        tracking: css.letterSpacing,
        columns: r.getAttribute('max-column-count'),
        image: r.getAttribute('bgimg-url')?.split('?')[0].split('/').pop(),
        text: d.body.innerText.slice(0, 48),
      };
    });
  const wait = async (p, expected) => {
    let actual;
    for (let i = 0; i < 100; i++) {
      actual = await observe(p).catch(() => ({}));
      if (
        Object.entries(expected).every(([k, v]) =>
          v instanceof RegExp ? v.test(actual[k]) : actual[k] === v,
        )
      )
        return actual;
      await delay(110);
    }
    console.log('expected', expected, 'actual', actual, images, errors);
    throw Error('Reading view mismatch');
  };
  const button = (n) => page.getByRole('button', { name: n, exact: true });
  const title = (n) => page.getByTitle(n, { exact: true });
  const shot = async (n) => page.screenshot({ path: join(out, n + '.png') });
  const shared = {
    ink: 'rgb(22, 66, 90)',
    background: 'rgb(241, 226, 211)',
    weight: '500',
    family: /SourceHan/,
    tracking: '1.1px',
    columns: '1',
    font: /SourceHan/,
    image: 'bg2.jpg',
    text: /Nora 漢字/,
  };
  console.log('PASS shared view', await wait(page, shared));
  assert(images.some(([n, status]) => n.endsWith('/bg2.jpg') && status === 200));
  assert.deepEqual(writes, []);
  await shot('shared');
  const peer = await login();
  await peer.goto(book);
  await wait(peer, shared);
  await title('排版与主题').click();
  await page.locator('summary').getByText('自定义 CSS').click();
  await page.getByLabel('在此浏览器启用').check();
  await wait(page, { ink: 'rgb(48, 101, 9)' });
  await button('关闭排版').click();
  await wait(peer, shared);
  assert.deepEqual(writes, []);
  console.log('PASS local-only CSS consent, second profile retains original colors');
  await title('目录与书签').click();
  await button('分章设置').click();
  await page.getByLabel('目录来源').selectOption({ label: '合成分章' });
  await button('预览目录').click();
  await button('应用到本书').click();
  await page
    .locator('aside')
    .getByText('標記甲', { exact: true })
    .or(page.locator('aside').getByText('标记甲', { exact: true }))
    .first()
    .waitFor();
  await button('替换规则').click();
  await page.getByLabel('启用 Nora').check();
  await wait(page, { text: /诺拉|諾拉/ });
  await wait(peer, shared);
  await page.reload();
  await wait(page, { text: /诺拉|諾拉/, ink: 'rgb(48, 101, 9)' });
  await title('目录与书签').click();
  await button('分章设置').click();
  await page.getByText('当前目录 · 合成分章').waitFor();
  await shot('rules');
  await button('返回目录').click();
  await button('关闭目录与书签').click();
  console.log('PASS shared rules and split applied only by explicit local choice, retained after reload');
  await page.context().setOffline(true);
  await peer.evaluate(async () => {
    const { requestJson } = await import('/src/api/client.ts');
    const { values } = await requestJson('/api/preferences/values/reading');
    await requestJson('/api/preferences/reading', {
      method: 'PATCH',
      body: JSON.stringify({
        bgimg: JSON.stringify({ ...JSON.parse(values.bgimg), selectedMode: 'day' }),
        font: JSON.stringify({ name: 'system', label: 'system', path: 'system' }),
        customCSS: 'p { color: rgb(95, 10, 5) !important; }',
        readTheme: JSON.stringify({
          id: null,
          backgroundColor: 'FFE9F2FA',
          textColor: 'FF133856',
          backgroundImagePath: '',
        }),
      }),
    });
  });
  await wait(peer, { ink: 'rgb(19, 56, 86)', family: /system-ui/, image: 'bg1.jpg' });
  await wait(page, { ink: 'rgb(48, 101, 9)' });
  await page.context().setOffline(false);
  await wait(page, {
    ink: 'rgb(19, 56, 86)',
    image: 'bg1.jpg',
    family: /system-ui/,
    background: 'rgb(233, 242, 250)',
    text: /诺拉|諾拉/,
  });
  await shot('reconnected');
  assert.deepEqual(writes, [['bgimg', 'font', 'customCSS', 'readTheme']]);
  assert.deepEqual(errors, []);
  console.log(
    'PASS reconnect receives color, day image and font changes, changed CSS stays disabled and local replacement remains',
  );
  // Exercise the real asset endpoint and two authenticated profiles together.
  // Selecting UI typography must never write the book's font or move its page.
  const cursor = () =>
    page.evaluate(() => document.querySelector('iframe').contentWindow.reader.view.lastLocation.cfi);
  const before = await cursor();
  const uiReady = (p, custom) =>
    p.waitForFunction((wanted) => {
      const family = getComputedStyle(document.body).fontFamily.split(',')[0].replaceAll('"', '');
      return wanted
        ? family.startsWith('AnxUI') && document.fonts.check('16px ' + family)
        : !family.startsWith('AnxUI');
    }, custom);
  await peer.goto(url + '/settings?section=appearance');
  const picker = peer.getByLabel('界面字体', { exact: true });
  await picker.waitFor();
  assert.equal(await picker.inputValue(), 'system');
  const name = 'UI-Test-Serif.otf';
  const choose = peer.waitForEvent('filechooser');
  await peer.getByRole('button', { name: '上传字体', exact: true }).click();
  await (
    await choose
  ).setFiles({
    name,
    mimeType: 'font/otf',
    buffer: await readFile('assets/fonts/SourceHanSerifSC-Bold.otf'),
  });
  const choice = picker.locator('option', { hasText: name });
  await choice.waitFor({ state: 'attached' });
  assert.equal(await picker.inputValue(), 'system');
  const id = await choice.getAttribute('value');
  assert.match(id, /^anxFont_[0-9a-f]{12}$/);
  await picker.selectOption(id);
  await Promise.all([uiReady(page, true), uiReady(peer, true)]);
  const toolbar = page.getByTitle('排版与主题', { exact: true });
  assert.match(await toolbar.evaluate((b) => getComputedStyle(b).fontFamily), /AnxUI/);
  await wait(page, { family: /system-ui/ });
  assert.equal(await cursor(), before);
  await shot('shared-ui-font');
  await peer.reload();
  await uiReady(peer, true);
  assert.equal(await picker.inputValue(), id);
  await peer
    .getByRole('navigation', { name: '设置分类' })
    .getByRole('button', { name: '阅读', exact: true })
    .click();
  const asset = peer
    .getByText(name + ' · ', { exact: false })
    .filter({ visible: true })
    .first();
  await asset.waitFor();
  peer.once('dialog', (dialog) => void dialog.accept());
  await asset.locator('..').getByTitle('移除字体', { exact: true }).click();
  await Promise.all([uiReady(page, false), uiReady(peer, false)]);
  await peer
    .getByRole('navigation', { name: '设置分类' })
    .getByRole('button', { name: '外观', exact: true })
    .click();
  await peer.getByText('所选字体不可用，已暂用系统字体。', { exact: false }).first().waitFor();
  const reset = peer.waitForResponse(
    (r) => r.request().method() === 'PATCH' && new URL(r.url()).pathname === '/api/preferences/appearance',
  );
  await picker.selectOption('system');
  assert.equal((await (await reset).json()).values.interfaceFont, 'system');
  assert.equal(await picker.inputValue(), 'system');
  assert.equal(await cursor(), before);
  await wait(page, { family: /system-ui/ });
  assert.deepEqual(writes.slice(1), [['interfaceFont'], ['interfaceFont']]);
  assert.deepEqual(errors, []);
  console.log(
    'PASS custom interface font uploaded, applied to the other profile’s toolbar, persisted on reload and fell back after removal without changing the book font or location',
  );
} finally {
  await browser?.close();
  await dev?.close();
  if (server && server.exitCode === null) {
    const done = once(server, 'exit');
    server.kill('SIGTERM');
    await done;
  }
  await rm(root, { recursive: true, force: true });
}

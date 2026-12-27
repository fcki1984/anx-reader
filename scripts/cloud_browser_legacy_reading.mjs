// Disposable 2.0.17-format backup -> Dart importer -> real book view in two browser profiles.
import assert from 'node:assert/strict';
import { spawn, execFileSync } from 'node:child_process';
import { mkdir, mkdtemp, copyFile, writeFile, rm } from 'node:fs/promises';
import { tmpdir } from 'node:os';
import { join, resolve } from 'node:path';
import { createServer } from 'node:http';
import { once } from 'node:events';
import { setTimeout as delay } from 'node:timers/promises';
import { createServer as viteServer } from '../web_client/node_modules/vite/dist/node/index.js';
import { makeEpub } from './cloud_browser_epub_fixture.mjs';

const playwright = await import(process.env.PLAYWRIGHT || 'playwright-core');
const engine = process.env.ENGINE === 'webkit' ? 'webkit' : 'chromium';
const root = await mkdtemp(join(tmpdir(), 'legacy-pages-'));
const host = '127.0.0.1';
const password = crypto.randomUUID();
const dir = join(root, 'archive');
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
  for (const kind of ['file', 'font', 'bgimg']) await mkdir(join(dir, kind), { recursive: true });
  await copyFile('scripts/fixtures/legacy_reading_2_0_17.json', join(dir, 'anx_shared_prefs.json'));
  await copyFile(
    'assets/fonts/SourceHanSerifSC-Regular.otf',
    join(dir, 'font', 'SourceHanSerifSC-Regular.otf'),
  );
  for (const name of ['bg1.jpg', 'bg2.jpg'])
    await copyFile(join('assets/images/bgimg', name), join(dir, 'bgimg', name));
  await writeFile(
    join(dir, 'file', 'sample.epub'),
    makeEpub('Nora', '<h1>标记甲</h1><p>Nora 汉字</p><p>标记乙</p><p>雪花</p>'),
  );
  execFileSync(
    'python3',
    [
      '-c',
      `
import sqlite3,zipfile,os
with sqlite3.connect('app_database.db') as db:
 db.execute('CREATE TABLE tb_books (id INTEGER, file_path TEXT, title TEXT, author TEXT, description TEXT, cover_path TEXT)')
 db.execute("INSERT INTO tb_books VALUES (1,'file/sample.epub','雪花','同名书',NULL,'')")
with zipfile.ZipFile('../source.zip','w',zipfile.ZIP_DEFLATED) as z:
 for folder,_,names in os.walk('.'):
  for name in names:z.write(os.path.join(folder,name))
`,
    ],
    { cwd: dir },
  );
  const args = ['import', '--from-local-backup', join(root, 'source.zip')];
  const preview = JSON.parse(dart(...args, '--dry-run'));
  assert.deepEqual(preview.errors, []);
  const report = JSON.parse(dart(...args, '--confirm', preview.fingerprint));
  assert(report.applied);
  assert.deepEqual(
    [report.bookBlobsIngested, report.bgimgBlobsIngested, report.fontBlobsIngested],
    [1, 2, 1],
  );
  console.log(
    'PASS imported synthetic local ZIP, EPUB, two images, font',
    report.readingByKind,
    report.preferencesImported,
  );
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
        background: getComputedStyle(document.querySelector('.anx-reader-header').parentElement.parentElement)
          .backgroundColor,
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
  const migrated = {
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
  console.log('PASS migrated view', await wait(page, migrated));
  assert(images.some(([n, status]) => n.endsWith('/bg2.jpg') && status === 200));
  assert.deepEqual(writes, []);
  await shot('migrated');
  const peer = await login();
  await peer.goto(book);
  await wait(peer, migrated);
  await title('排版与主题').click();
  await page.locator('summary').getByText('自定义 CSS').click();
  await page.getByLabel('在此浏览器启用').check();
  await wait(page, { ink: 'rgb(48, 101, 9)' });
  await button('关闭排版').click();
  await wait(peer, migrated);
  assert.deepEqual(writes, []);
  console.log('PASS local-only CSS consent, second profile retains original colors');
  await title('目录与书签').click();
  await button('调整目录').click();
  await page.getByLabel('目录来源').selectOption({ label: '合成分章' });
  await button('预览目录').click();
  await button('应用到本书').click();
  await page
    .locator('aside')
    .getByText('標記甲', { exact: true })
    .or(page.locator('aside').getByText('标记甲', { exact: true }))
    .first()
    .waitFor();
  await button('正文替换').click();
  await page.getByLabel('启用 Nora').check();
  await wait(page, { text: /诺拉|諾拉/ });
  await wait(peer, migrated);
  await page.reload();
  await wait(page, { text: /诺拉|諾拉/, ink: 'rgb(48, 101, 9)' });
  await title('目录与书签').click();
  await button('调整目录').click();
  await page.getByText('当前目录 · 合成分章').waitFor();
  await shot('rules');
  await button('返回目录').click();
  await button('关闭目录与书签').click();
  console.log('PASS imported rules and split applied only by explicit local choice, retained after reload');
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

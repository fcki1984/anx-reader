// Run at the 2.1 repo root. All instances, libraries and accounts are temporary.
import assert from 'node:assert/strict';
import { execFileSync, spawn } from 'node:child_process';
import fs from 'node:fs/promises';
import { once } from 'node:events';
import { createInterface } from 'node:readline';
import path from 'node:path';
import http from 'node:http';
import { setTimeout as delay } from 'node:timers/promises';
const root = process.cwd();
const web = path.join(root, 'web_client');
const { createServer } = await import(web + '/node_modules/vite/dist/node/index.js');
const work = process.env.TMPDIR || (await import('node:os')).tmpdir();
const { chromium, webkit } = await import(process.env.PLAYWRIGHT || 'playwright-core');
const output = process.env.EVIDENCE;
if (!output) throw new Error('Set EVIDENCE to a disposable directory');
await fs.mkdir(output, { recursive: true });
const dir = await fs.mkdtemp(path.join(work, 'anx-import-matrix-'));
const host = '127.0.0.1';
const password = crypto.randomUUID();
const serverDir = path.join(root, 'server');
const args = ['bin/server.dart', '--data-dir', dir];
let server, browser, vite, page;
const wait = async (f, ms = 40000) => {
  const end = Date.now() + ms;
  let last;
  do {
    try {
      if (await f()) return;
    } catch (e) {
      last = e;
    }
    await delay(120);
  } while (Date.now() < end);
  throw last || Error('timed out ' + f);
};
const port = async () => {
  const s = http.createServer();
  s.listen(0, host);
  await once(s, 'listening');
  const p = s.address().port;
  s.close();
  await once(s, 'close');
  return p;
};
try {
  const init = spawn('dart', [...args, 'init-auth', '--password', password], {
    cwd: serverDir,
    stdio: 'ignore',
  });
  assert.equal((await once(init, 'exit'))[0], 0);
  // The CLI binds its own ephemeral port. Do not rely on an arbitrary
  // service answering /health between choosing a port and starting Dart.
  server = spawn('dart', [...args, 'serve', '--host', host, '--port', '0'], {
    cwd: serverDir,
    detached: true,
    stdio: ['ignore', 'pipe', 'ignore'],
  });
  const lines = createInterface({ input: server.stdout });
  let address;
  lines.on('line', (line) => {
    const found = line.match(/listening on (http:\/\/127\.0\.0\.1:\d+) /);
    if (found && line.includes('(data: ' + dir + ')')) address = found[1];
  });
  await wait(() => !!address || server.exitCode !== null, 180000);
  assert(address, 'the temporary Dart server did not start');
  assert((await fetch(address + '/api/health')).ok);
  vite = await createServer({
    root: web,
    configFile: path.join(web, 'vite.config.ts'),
    cacheDir: dir + '/vite-cache',
    server: {
      host,
      port: await port(),
      strictPort: true,
      watch: null,
      hmr: false,
      proxy: { '/api': { target: address } },
    },
    logLevel: 'error',
  });
  await vite.listen();
  const url = vite.resolvedUrls.local[0];
  browser = process.env.WEBKIT
    ? await webkit.launch({ executablePath: process.env.WEBKIT })
    : await chromium.launch({
        executablePath: process.env.CHROME || '/tmp/chromium',
        headless: true,
        args: [
          '--no-sandbox',
          '--disable-gpu',
          '--disable-background-networking',
          '--host-resolver-rules=MAP * ~NOTFOUND, EXCLUDE 127.0.0.1',
        ],
      });
  const version = browser.version();
  console.log(process.env.WEBKIT ? 'WebKit' : 'Chromium', version);
  page = await browser.newPage({ viewport: { width: 390, height: 800 }, timezoneId: 'Asia/Shanghai' });
  const errors = [];

  page.on('request', (req) => {
    const u = new URL(req.url());

    if (u.origin !== new URL(url).origin && u.protocol.startsWith('http')) errors.push('external request');
  });
  page.setDefaultTimeout(15000);
  const snap = async (name) => {
    await page.waitForTimeout(300);
    const widths = await page.evaluate(() => [document.documentElement.scrollWidth, innerWidth]);
    assert(widths[0] <= widths[1]);
    await page.screenshot({ path: output + '/' + version.split('.')[0] + '-' + name + '.png' });
  };
  const api = async (method, path, body, headers = {}) => {
    const r = await fetch(address + '/api/' + path, {
      method,
      headers: { 'Content-Type': 'application/json', ...headers },
      body: body === undefined ? undefined : JSON.stringify(body),
    });
    const json = await r.json();
    assert(r.ok, path + ' ' + JSON.stringify(json));
    return json;
  };
  const phone = await api('POST', 'auth/login', {
    mode: 'device',
    password,
    deviceName: '合成手机',
    platform: 'android',
  });
  const headers = {
    authorization: 'Bearer ' + phone.token,
    'x-anx-library': phone.libraryId,
    'x-anx-generation': phone.generation,
  };
  const read = (path) => api('GET', path, undefined, headers);
  const button = (name) => page.getByRole('button', { name, exact: true });
  const nav = page.getByRole('navigation', { name: '主导航' });

  await page.goto(url);
  await page.locator('input[type=password]').waitFor();

  await page.locator('input[type=password]').fill(password);
  await page.locator('form button[type=submit]').click();
  await nav.waitFor();
  assert.equal(await nav.getByRole('link').count(), 5);
  assert.deepEqual((await read('preferences/values/appearance')).values, {});
  console.log('PASS empty library login and no default write');

  const { createHash } = await import('node:crypto');
  const digest = (b) => createHash('sha256').update(b).digest('hex');
  const { makeEpub } = await import('./cloud_browser_epub_fixture.mjs');
  const reports = [],
    files = path.join(dir, 'samples');
  await fs.mkdir(files);
  execFileSync('python3', ['scripts/cloud_format_fixture.py', files]);
  await fs.writeFile(path.join(files, 'Morning.EPuB'), makeEpub('CoveWave'));
  execFileSync('dart', ['server/test/pdf_fixture.dart', path.join(files, 'Lake.pdf')]);
  const check = (v, name, detail = '') => {
    console.log(v ? 'PASS' : 'FAIL', name, detail);
    if (!v) errors.push(name);
  };
  const expected = {
    'Morning.EPuB': 'CoveWave',
    'Palm.MOBI': 'CovePalm',
    'Compressed.mobi': 'CoveCompressed',
    'Dictionary.mobi': 'CoveDictionary',
    'Hybrid.Mobi': 'CoveHybrid',
    'Indexed.AzW3': 'CoveIndexed',
    'Extended.azw3': 'CoveExtended',
    'Book.FB2': 'CoveSingle',
    'Cyrillic.fb2': 'Голубая бухта',
    'Packed.fb2.zip': 'CovePacked',
    'Mixed.FB2.ZIP': 'CoveMixed',
    'Legacy.Fb2.zIp': 'CoveLegacy',
    'Poem.TXT': 'CovePoem',
    'Legacy.txt': '海湾渔船',
    'Lake.pdf': 'pdf',
    'Strips.CbZ': 'cbz',
  };
  const valid = Object.keys(expected);
  const broken = ['Broken.mobi', 'Broken.fb2', 'Broken.fb2.zip', 'Broken.pdf', 'Broken.cbz', 'Broken.epub'];

  page.on('pageerror', (e) => console.log('browser exception', e.message.slice(0, 150)));
  page.on('response', async (r) => {
    if (!r.url().includes('/api/books/import')) return;
    const name = decodeURIComponent(r.request().headers()['x-filename']);
    reports.push({ name, status: r.status() });
    if (!name.startsWith('retry-')) console.log('upload', name, r.status());
  });
  const picker = page.locator('input[type=file]').first();
  const upload = async (names) => {
    const start = reports.length;
    await picker.setInputFiles(names.map((n) => path.join(files, n)));
    await wait(() => reports.length >= start + names.length);
    await button('导入').waitFor();
    await wait(() => button('导入').isEnabled());
  };
  const samples = [...valid, ...broken];
  const comic = (name) => /\.cbz$/i.test(name);
  await button('漫画').click();
  assert.equal(await picker.getAttribute('accept'), '.cbz');
  await upload(samples.filter(comic));
  await button('书籍').click();
  assert(!/cbz/i.test(await picker.getAttribute('accept')));
  await upload(samples.filter((name) => !comic(name)));
  const books = (await read('books')).books;
  check(books.length === valid.length, 'only valid books registered', books.length);
  for (const name of broken) check(reports.find((r) => r.name === name)?.status === 400, 'rejected ' + name);
  await snap('matrix');
  if (process.env.CHECK_FB2_SEARCH || process.env.CHECK_KF8_SEARCH) {
    const before = await read('search?scope=passages&q=CoveIndexed');
    assert.equal(before.status.indexing, false);
    assert.equal(before.status.indexedBooks, 0);
    assert.equal(before.hits.length, 0);
    await nav.getByRole('link', { name: '设置' }).click();
    await page.getByRole('button', { name: /书籍索引与检索/ }).click();
    await page.getByTestId('settings-reindex-btn').click();
    await wait(async () => (await read('search/status')).indexedBooks > 0);
    await nav.getByRole('link', { name: '书架' }).click();
  }
  if (process.env.CHECK_FB2_SEARCH) {
    await button('在全库查找').click();
    const modal = page.getByTestId('global-search-modal');
    const query = modal.getByLabel('全库关键词');
    const preview = modal.getByTestId('global-search-preview');
    const before = new Map(books.map((b) => [b.bookKey, [b.lastReadPosition, b.readingPercentage]]));
    for (const [name, marker] of Object.entries(expected)) {
      if (!/\.fb2(\.zip)?$/i.test(name)) continue;
      await query.fill(marker);
      const hit = modal.locator('[data-testid^="global-search-hit-"]').filter({ hasText: marker });
      await hit.first().waitFor({ timeout: 60000 });
      assert.equal(await hit.count(), 1);
      const title = name.replace(/\.fb2(\.zip)?$/i, '');
      assert((await hit.innerText()).includes(title));
      await hit.click();
      await preview.getByText(/当前只能预览/).waitFor();
      const text = await preview.innerText();
      assert(text.includes(title) && text.includes('First') && text.includes(marker));
      assert(!text.includes('Small Boats'));
      assert.equal(await preview.getByRole('button', { name: /继续读|打开书籍/ }).count(), 0);
      if (marker === 'CoveMixed' || marker.includes('бухта')) await snap('search-' + name);
      await button('返回结果').click();
      console.log('PASS FB2 preview', name, marker);
    }
    await button('关闭全库搜索').click();
    assert.equal(new URL(page.url()).pathname, '/');
    for (const b of (await read('books')).books) {
      assert.deepEqual([b.lastReadPosition, b.readingPercentage], before.get(b.bookKey));
    }
    console.log('PASS FB2 previews never navigate or change reading progress');
  }
  const kf8 = new Set(['Indexed.AzW3', 'Extended.azw3', 'Hybrid.Mobi']);
  const chapters = (marker) =>
    [1, 2].map((n) =>
      ['Coast ' + n, marker + ' ' + n + ' 1', 'Middle current', marker + ' ' + n + ' 2', 'End current'].join(
        ' ',
      ),
    );
  if (process.env.CHECK_KF8_SEARCH) {
    // All unprotected Kindle variants in this matrix must produce passages,
    // including the two indexed chapters. The CBZ is intentionally excluded.
    await wait(async () => {
      const { status } = await read('search?scope=passages&q=CoveIndexed');
      return !status.indexing && status.indexedBooks + status.failedBooks === valid.length - 1;
    }, 90000);
    const { status } = await read('search?scope=passages&q=CoveIndexed');
    assert.equal(status.indexedBooks, valid.length - 1, JSON.stringify(status));
    assert.equal(status.failedBooks, 0);
    console.log('PASS all eligible documents indexed', status.indexedBooks);
    await button('在全库查找').click();
    const modal = page.getByTestId('global-search-modal');
    for (const name of kf8) {
      const marker = expected[name];
      const { hits } = await read('search?scope=passages&q=' + marker);
      const byIndex = hits.sort((a, b) => a.sectionIndex - b.sectionIndex);
      assert.equal(hits.length, 2);
      assert.deepEqual(
        byIndex.map((h) => h.preview.replace(/\s+/g, ' ')),
        chapters(marker),
      );
      assert.deepEqual(
        byIndex.map((h) => h.chapter),
        ['Coast 1', 'Coast 2'],
      );
      assert(byIndex.every((h) => h.sectionTotal === 2 && h.locator === '' && h.bookKey === hits[0].bookKey));
      await modal.getByLabel('全库关键词').fill(marker);
      const second = modal
        .locator('[data-testid^="global-search-hit-"]')
        .filter({ hasText: marker + ' 2 2' });
      await second.click();
      const preview = modal.getByTestId('global-search-preview');
      await preview.getByText(/当前只能预览/).waitFor();
      assert.equal(
        (await preview.locator('blockquote').innerText()).replace(/\s+/g, ' '),
        chapters(marker)[1],
      );
      assert.equal(await preview.getByTestId('global-search-continue').count(), 0);
      if (name === 'Hybrid.Mobi') await snap('kf8-second');
      await button('返回结果').click();
      console.log('PASS ordered KF8 article and second preview', name);
    }
    await button('关闭全库搜索').click();
    for (const term of ['ExcludedFlow', 'fallback']) {
      assert.equal((await read('search?scope=passages&q=' + term)).hits.length, 0);
    }
    console.log('PASS neither auxiliary CSS nor the MOBI6 fallback enters the index');
  }
  const reader = await browser.newPage({ viewport: { width: 540, height: 860 } });
  reader.setDefaultTimeout(20000);
  reader.on('console', (m) => {
    if (m.type() === 'error') console.log('reader', m.text().slice(0, 185));
  });
  reader.on('pageerror', (e) => console.log('reader error', e.message.slice(0, 150)));
  await reader.context().addCookies(await page.context().cookies());
  for (const [name, marker] of Object.entries(expected)) {
    const sourceBytes = await fs.readFile(path.join(files, name));
    const book = books.find(
      (b) => b.bookKey === 'md5:' + createHash('md5').update(sourceBytes).digest('hex'),
    );
    if (!book?.bookKey) {
      check(false, 'missing ' + name);
      continue;
    }
    const bytes = sourceBytes;
    const key = encodeURIComponent(book.bookKey);
    const raw = await fetch(address + '/api/books/' + key + '/original', { headers });
    check(raw.ok && digest(Buffer.from(await raw.arrayBuffer())) === digest(bytes), 'original ' + name);
    await reader.goto(url + 'read/' + key);
    try {
      await reader.waitForFunction((marker) => {
        if (marker === 'pdf')
          return (
            !!document.querySelector('.anx-pdf-text-layer') &&
            [...document.querySelectorAll('canvas')].some(
              (c) => c.width > 160 && c.getContext('2d').getImageData(80, 80, 1, 1).data[2] > 85,
            )
          );
        if (marker === 'cbz')
          return [...document.querySelectorAll('img')].some(
            (i) => i.complete && i.naturalWidth === 128 && i.naturalHeight === 160,
          );
        const view = document.querySelector('iframe')?.contentWindow.reader?.view;
        return (
          !!view?.lastLocation?.cfi &&
          view.renderer?.getContents?.().some(({ doc }) => doc?.body?.innerText?.includes(marker))
        );
      }, marker);
      if (kf8.has(name)) {
        const rendered = await reader.evaluate(async () => {
          const { sections } = document.querySelector('iframe').contentWindow.reader.view.book;
          return Promise.all(
            sections.map(async (section) => {
              const doc = await section.createDocument();
              return Array.from(doc.body.children, (child) => child.textContent.trim()).join(' ');
            }),
          );
        });
        assert.deepEqual(rendered, chapters(marker));
        console.log('PASS Foliate reconstructed two ordered sections', name);
      }
      check(true, 'reader ' + name, marker);
    } catch {
      check(
        false,
        'reader ' + name,
        await reader.evaluate(() => [
          location.pathname,
          document.body.innerText.slice(0, 120),
          document
            .querySelector('iframe')
            ?.contentWindow.reader?.view?.renderer?.getContents?.()
            .map(({ doc }) => doc?.body?.innerText?.slice(0, 100)),
        ]),
      );
    }
    await reader.screenshot({ path: output + '/' + version.split('.')[0] + '-' + name + '.png' });
  }
  await reader.close();
  // Only transient failures are simulated. Every retry that succeeds goes to
  // the same real Dart service, with the original library and folder headers.
  const failed = page.getByRole('region', { name: '导入失败清单' });
  const count = async (n) =>
    wait(
      // A retry moves an entry from failures to the in-flight queue. Wait
      // until those writes finish before comparing the server catalogue.
      async () => (await failed.locator('li').count()) === n &&
        !(await page.getByRole('region', {name:'导入进度'}).count()) && (await button('导入').isEnabled()),
      90000,
    );
  await count(broken.length);
  const replace = (old, name) =>
    failed.getByLabel('重新选择 ' + old, { exact: true }).setInputFiles(path.join(files, name));
  await replace('Broken.mobi', 'Palm.MOBI');
  await count(broken.length - 1);
  assert.equal(reports.at(-1).status, 200);
  assert.equal((await read('books')).books.length, valid.length);
  await button('关闭失败清单').click();
  await count(0);
  console.log('PASS individual replacement by a duplicate and explicit dismissal');
  const batch = Array.from({ length: 100 }, (_, i) => 'retry-' + i + '.fb2');
  const dragged = [batch[0], ...Array.from({ length: 10 }, (_, i) => 'retry-' + (i + 100) + '.fb2')];
  const xml = (n, target) =>
    '<FictionBook><body><section><p>' + target + ' ' + n + '</p></section></body></FictionBook>';
  const expectedFiles = new Map();
  const addExpected = (data, group) => {
    const key = 'md5:' + createHash('md5').update(data).digest('hex');
    assert(!expectedFiles.has(key));
    expectedFiles.set(key, { group, sha: digest(data) });
    return key;
  };
  for (const name of batch) {
    const data = xml(name, 'root');
    await fs.writeFile(path.join(files, name), data);
    if (name !== batch[6]) addExpected(data, 'group:root');
  }
  let outage = true,
    stubborn = batch[31];
  const attempts = [];
  await page.route('**/api/books/import*', (route) => {
    const name = decodeURIComponent(route.request().headers()['x-filename']);
    if (name.startsWith('retry-')) {
      attempts.push(name);
      if (outage || name === stubborn)
        return route.fulfill({ status: 503, json: { error: 'test_unavailable' } });
    }
    return route.continue();
  });
  await upload(batch);
  await count(100);
  await button('书架管理').click();
  await button('新建文件夹').click();
  await page.getByLabel('文件夹名', { exact: true }).fill('海岸');
  await button('保存').click();
  await page.getByText('管理文件夹（含空文件夹）', { exact: true }).click();
  await button('海岸 · 本架 0 本').click();
  await button('手动排序').waitFor();
  const group = (await read('groups')).groups.find((g) => g.name === '海岸').groupKey;
  const dropFiles = dragged.map((name) => ({ name, data: xml(name, 'coast') }));
  for (const file of dropFiles) addExpected(file.data, group);
  await page.locator('input[type=file][multiple]').evaluate((input, files) => {
    const dataTransfer = new DataTransfer();
    for (const f of files) dataTransfer.items.add(new File([f.data], f.name));
    input
      .closest('header')
      .dispatchEvent(new DragEvent('drop', { bubbles: true, cancelable: true, dataTransfer }));
  }, dropFiles);
  await count(111);
  assert.equal((await read('books')).books.length, valid.length);
  const duplicateRows = failed.locator('li').filter({ hasText: 'retry-0.fb2' });
  assert.equal(await duplicateRows.count(), 2);
  assert.match(await duplicateRows.first().innerText(), /根目录/);
  assert.match(await duplicateRows.last().innerText(), /海岸/);
  await snap('failures-111');
  console.log('PASS picker and drop retain 111 rows across two folders, including the same filename');
  outage = false;
  await button('重试 ' + batch[0])
    .first()
    .click();
  await count(110);
  assert.match(await duplicateRows.innerText(), /海岸/);
  await button('重试 ' + stubborn).click();
  await wait(() => attempts.length === 113);
  await count(110);
  assert.equal(await button('重试 ' + stubborn).count(), 1);
  const replacement = xml('replacement', 'root');
  await fs.writeFile(path.join(files, 'corrected.FB2'), replacement);
  addExpected(replacement, 'group:root');
  await replace(batch[6], 'corrected.FB2');
  await count(109);
  console.log('PASS individual retry, failed retry, replacement and duplicate-name isolation');
  await button('重试失败项').click();
  await count(1);
  assert.equal(await button('重试 ' + stubborn).count(), 1);
  await snap('failures-1');
  await button('重试 ' + stubborn).click();
  await wait(() => attempts.filter((n) => n === stubborn).length === 4);
  await count(1);
  await button('重试 ' + stubborn).waitFor();
  console.log('PASS repeated failures retained after batch retry');
  const last = stubborn;
  stubborn = null;
  await button('重试 ' + last).click();
  await count(0);
  assert.equal(await failed.count(), 0);
  const finished = (await read('books')).books;
  assert.equal(finished.length, valid.length + expectedFiles.size);
  for (const [key, item] of expectedFiles) {
    const saved = finished.find((b) => b.bookKey === key);
    assert(saved, 'missing ' + key);
    assert.equal(saved.groupKey, item.group);
    assert.equal(saved.fileSha256, item.sha);
  }
  assert.equal(attempts.filter((n) => n === batch[6]).length, 1);
  assert.equal(attempts.filter((n) => n === batch[0]).length, 4);
  assert.equal(attempts.filter((n) => n === last).length, 5);
  console.log('PASS recovered all ' + expectedFiles.size + ' by SHA-256, MD5 key and original destination');

  if (process.env.CHECK_KF8_SEARCH) {
    // Unlike the three complete samples this file omits the owning-file tag.
    // Header checks alone cannot tell if the raw text is reconstructible.
    await upload(['Incomplete.azw3']);
    const source = await fs.readFile(path.join(files, 'Incomplete.azw3'));
    const key = 'md5:' + createHash('md5').update(source).digest('hex');
    const pending = await read('search?scope=passages&q=CoveIndexed&bookKey=' + encodeURIComponent(key));
    assert.equal(pending.status.pendingBooks, 1);
    await api('POST', 'search/reindex', { background: true, bookKey: key, fileSha256: digest(source) }, headers);
    await wait(async () => !(await read('search/status')).indexing);
    const before = await read('search?scope=passages&q=CoveIndexed&bookKey=' + encodeURIComponent(key));
    assert.equal(before.hits.length, 0);
    assert.equal(before.status.failedBooks, 1);
    console.log('PASS incomplete fragment index reported as failed, no raw fallback');
  }
  assert.deepEqual(errors, []);
  console.log('PASS all matrix items');
} catch (e) {
  console.error(e.message);
  if (page)
    console.error(
      (
        await page
          .locator('body')
          .innerText()
          .catch(() => '')
      ).slice(0, 650),
    );
  process.exitCode = 1;
} finally {
  await browser?.close();
  await vite?.close();
  if (server?.exitCode === null) {
    process.kill(-server.pid, 'SIGTERM');
    await once(server, 'exit');
  }
  await fs.rm(dir, { recursive: true, force: true });
}

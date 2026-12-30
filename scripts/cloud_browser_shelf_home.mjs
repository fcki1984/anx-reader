// Only called by shared_display_test.dart with a new loopback library.
import { createServer } from '../web_client/node_modules/vite/dist/node/index.js';
import assert from 'node:assert/strict';
import { mkdir } from 'node:fs/promises';
import { resolve } from 'node:path';
import { comic, readingLocation, until } from './cloud_browser_reader_fixture.mjs';
import { makeEpub } from './cloud_browser_epub_fixture.mjs';

const { chromium, webkit } = await import(process.env.PLAYWRIGHT || 'playwright-core');
const port = Number(process.env.ANX_SYNTHETIC_PORT);
assert(Number.isInteger(port) && port > 0 && port < 65536);
const password = process.env.ANX_SYNTHETIC_PASSWORD;
assert(password);
const dev = await createServer({
  root: resolve('../web_client'),
  server: { host: '127.0.0.1', port: 0, hmr: false, watch: null,
    proxy: { '/api': { target: 'http://127.0.0.1:' + port } } },
  logLevel: 'error',
});
const out = process.env.EVIDENCE;
const errors = [], changes = [], pages = [];
let browser;
try {
  await dev.listen();
  const origin = 'http://127.0.0.1:' + dev.httpServer.address().port;
  const kit = process.env.ENGINE === 'webkit';
  browser = await (kit ? webkit : chromium).launch({ executablePath: process.env.CHROME,
    ...(kit ? {} : {args:['--disable-gpu','--no-sandbox','--host-resolver-rules=MAP * ~NOTFOUND, EXCLUDE 127.0.0.1']}) });
  console.log(kit ? 'WebKit' : 'Chromium', browser.version());
  async function snapshot(page, name) {
    await page.evaluate(() => document.fonts.ready);
    assert.deepEqual(await page.evaluate(() =>
      [...document.querySelectorAll('main,main>div,dialog[open],article[data-book]')]
        .filter((el) => el.scrollWidth > el.clientWidth + 2)
        .map((el) => [el.tagName, el.clientWidth, el.scrollWidth])), []);
    if (out) {
      await mkdir(out, {recursive:true});
      await page.screenshot({path: resolve(out, name + '.png')});
    }
  }
  async function open(width) {
    const page = await browser.newPage({ viewport: { width, height: 840 }, locale: 'zh-CN' });
    pages.push(page);
    page.setDefaultTimeout(11000);
    page.on('pageerror', (e) => errors.push(e.message));
    // Each browser needs its own real visit for device-bound cloud settings.
    const logged = await page.request.post(origin + '/api/auth/login', {
      headers: { Origin: origin, 'X-Anx-Client': 'web' },
      data: { password, mode: 'web' },
    });
    assert.equal(logged.status(), 200);
    await page.route('**/*', (route) => {
      const req = route.request(), url = new URL(req.url());
      if (url.origin !== origin) return route.abort();
      if (!url.pathname.startsWith('/api/')) return route.continue();
      if (req.method() === 'PATCH' && url.pathname === '/api/preferences/shelf')
        changes.push(req.postDataJSON());
      return route.continue();
    });
    return page;
  }
  const button = (page, name) => page.getByRole('button', { name, exact: true });
  const selected = (page, name) => button(page, name).getAttribute('aria-pressed');
  async function expectBooks(page, name, size) {
    await until(name + ' · ' + size, async () => await selected(page, name) === 'true'
      && (await page.locator('article[data-book]').count()) === size);
  }
  const desktop = await open(1360);
  await desktop.goto(origin);
  await desktop.getByText('把书籍拖到这里', {exact:false}).waitFor();
  assert.equal(await selected(desktop,'书籍'),'true');
  assert.equal(await button(desktop,'全部').count(),0);
  await button(desktop,'漫画').click();
  const add = async (name, buffer) => {
    const saved = desktop.waitForResponse((response) =>
      response.request().method() === 'POST' && response.url().includes('/api/books/import'));
    await desktop.locator('input[type=file]').first().setInputFiles(
      {name, mimeType:'application/octet-stream', buffer});
    const result = await saved;
    assert.equal(result.status(),201);
    return (await result.json()).bookKey;
  };
  const comicKey = await add('渔港记事.cbz',comic());
  await expectBooks(desktop,'漫画',1);
  await desktop.reload();
  await desktop.getByText('把书籍拖到这里',{exact:false}).waitFor();
  assert.equal(await selected(desktop,'书籍'),'true');
  assert.deepEqual(changes, []);
  console.log('PASS books by default, comics only library, explicit comic tab, no implicit preference write');
  await button(desktop,'书架管理').click();
  await button(desktop,'新建文件夹').click();
  await desktop.getByLabel('文件夹名',{exact:true}).fill('旅行');
  await button(desktop,'保存').click();
  await desktop.getByText('管理文件夹（含空文件夹）',{exact:true}).click();
  await button(desktop,'旅行 · 本架 0 本').click();
  await button(desktop,'手动排序').waitFor();
  const book = await add('渡口潮声.epub',makeEpub('渡口潮声','', '渡口潮声'));
  await expectBooks(desktop,'书籍',1);
  await add('松下札记.epub',makeEpub('松下', '', '松下札记'));
  await expectBooks(desktop,'书籍',2);
  assert.equal(await desktop.locator('[data-book="' + comicKey + '"]').count(),0);
  await desktop.reload();
  const folder = button(desktop,'打开文件夹 旅行，2 本');
  await folder.waitFor();
  await expectBooks(desktop,'书籍',0);
  await snapshot(desktop,'books-first');
  const mobile = await open(390);
  await mobile.goto(origin + '/settings');
  await button(mobile,'外观').click();
  const chooser = mobile.getByLabel('默认书架');
  await chooser.waitFor();
  assert.deepEqual(await chooser.locator('option').allTextContents(),['书籍','漫画']);
  async function choose(value) {
    const saved = mobile.waitForResponse((r) =>
      r.request().method() === 'PATCH' && r.url().endsWith('/api/preferences/shelf'));
    await chooser.selectOption(value);
    assert.equal((await saved).status(),200);
    await until('saved ' + value,async()=>await chooser.inputValue() === value);
  }
  await choose('comic');
  await chooser.scrollIntoViewIfNeeded();
  await snapshot(mobile,'mobile-home');
  await expectBooks(desktop,'书籍',0);
  await desktop.reload();
  await expectBooks(desktop,'漫画',1);
  assert.equal(await desktop.locator('[data-book="' + comicKey + '"]').count(),1);
  assert.equal(await folder.count(),0);
  await button(desktop,'书籍').click();
  await folder.click();
  await expectBooks(desktop,'书籍',2);
  await desktop.getByRole('searchbox').fill('渡口');
  await expectBooks(desktop,'书籍',1);
  await desktop.locator('[data-book="' + book + '"]').getByRole('button',{name:/^打开/}).click();
  await desktop.waitForFunction(readingLocation);
  await button(desktop,'返回书架').click();
  await expectBooks(desktop,'书籍',1);
  assert.equal(await desktop.getByRole('searchbox').inputValue(),'渡口');
  await button(desktop,'手动排序').waitFor();
  await button(desktop,'清除筛选').click();
  await expectBooks(desktop,'书籍',2);
  await button(desktop,'返回书架').click();
  await folder.waitFor();
  await button(desktop,'漫画').click();
  await button(desktop,'回收站').click();
  await desktop.getByText('回收站为空',{exact:true}).waitFor();
  assert.equal(await selected(desktop,'漫画'),'true');
  assert.equal(await button(desktop,'全部').count(),0);
  await button(desktop,'书籍').click();
  await button(desktop,'返回书架').click();
  await expectBooks(desktop,'漫画',1);
  console.log('PASS two profiles, folder and search retained on reader exit, trash independently filters two shelves');
  const delayed = await open(390);
  let release, begin;
  const hold = new Promise((ok)=>{release = ok;});
  const started = new Promise((ok)=>{begin = ok;});
  await delayed.route('**/api/preferences/values/shelf',async (route)=>{
    begin();
    await hold;
    await route.fallback();
  });
  await delayed.goto(origin,{waitUntil:'domcontentloaded'});
  await started;
  await button(delayed,'书籍').click();
  release();
  await button(delayed,'打开文件夹 旅行，2 本').waitFor();
  await expectBooks(delayed,'书籍',0);
  await button(delayed,'漫画').click();
  await expectBooks(delayed,'漫画',1);
  await snapshot(delayed,'mobile-comics');
  await choose('book');
  await desktop.reload();
  await folder.waitFor();
  await expectBooks(desktop,'书籍',0);
  assert.deepEqual(changes,[{webShelfHome:'comic'},{webShelfHome:'book'}]);
  assert.deepEqual(errors,[]);
  console.log('PASS explicit click during late preference fetch wins, two choices, mobile widths');
} catch (error) {
  for (const [i,page] of pages.entries()) {
    console.error((await page.locator('body').innerText().catch(()=> '')).slice(0,600));
    if (out) await page.screenshot({path:resolve(out,'failure-' + i + '.png')}).catch(()=>{});
  }
  console.error(errors);
  throw error;
} finally {
  await browser?.close();
  await dev.close();
}

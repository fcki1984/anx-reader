// Run from the repository root with CHROME and PLAYWRIGHT_CORE set to local
// binaries/modules. Imports a synthetic CID PDF into an ephemeral loopback hub.
import { spawn } from 'node:child_process';
import { once } from 'node:events';
import { copyFile, mkdir, mkdtemp, rm } from 'node:fs/promises';
import { tmpdir } from 'node:os';
import path from 'node:path';
import http from 'node:http';
import assert from 'node:assert/strict';
import { setTimeout as delay } from 'node:timers/promises';
import { createServer } from '../web_client/node_modules/vite/dist/node/index.js';
const { chromium } = await import(process.env.PLAYWRIGHT_CORE || 'playwright-core');
const root = await mkdtemp(path.join(tmpdir(), 'anx-cloud-pdf-'));
const password = crypto.randomUUID();
const running = new Set();
const host = '127.0.0.1';
const dir = process.env.EVIDENCE;
let vite, browser, page;
function dart(...args) {
  const cmd = spawn('dart', ['run', ...args], { cwd: 'server', stdio: 'inherit', detached: true });
  running.add(cmd);
  cmd.once('exit', () => running.delete(cmd));
  return cmd;
}
async function run(...args) {
  assert.equal((await once(dart(...args), 'exit'))[0], 0);
}
async function eventually(fn) {
  for (let i = 0; i < 400; i++) {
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
  if (process.env.ANX_TEST_RAPIDOCR) {
    // The test only uses an existing, pinned package. Never request PyPI.
    const models = path.join(root, 'data', 'models');
    await mkdir(models, { recursive: true });
    await copyFile(process.env.ANX_TEST_RAPIDOCR, path.join(models, 'rapidocr-1.4.4.whl'));
  }
  dart(...args, 'serve', '--host', host, '--port', String(port));
  await eventually(async () =>
    fetch(target + '/api/health')
      .then((r) => r.ok)
      .catch(() => false),
  );
  vite = await createServer({
    root: path.resolve('web_client'),
    cacheDir: path.join(root, 'vite'),
    logLevel: 'error',
    server: { host, port: 0, hmr: false, watch: null, proxy: { '/api': { target } } },
  });
  await vite.listen();
  browser = await chromium.launch({
    executablePath: process.env.CHROME,
    headless: true,
    args: [
      '--no-sandbox',
      '--disable-dev-shm-usage',
      '--disable-gpu',
      '--host-resolver-rules=MAP * ~NOTFOUND, EXCLUDE 127.0.0.1',
    ],
  });
  console.log('Chromium', browser.version());
  page = await browser.newPage({ viewport: { width: 390, height: 844 } });
  page.setDefaultTimeout(30000);
  const errors = [];
  page.on('pageerror', (e) => {
    errors.push(e.message);
    console.error(String(e));
  });
  let ranges = 0;
  page.on('response', (r) => {
    if (r.status() === 206 && r.url().includes('/file/')) {
      ranges++;
      console.log('PDF range', r.headers()['content-range']);
    } else if (r.status() === 200 && /^\/api\/pdf\/[^/]+\/block\/\d+$/.test(new URL(r.url()).pathname)) {
      ranges++;
      console.log('PDF block', new URL(r.url()).pathname, r.headers()['content-length']);
    }
    if (r.status() >= 400 && !r.url().includes('/auth/me'))
      console.log('HTTP', r.status(), new URL(r.url()).pathname);
  });
  const snap = async (label) => {
    assert(await page.evaluate(() => document.documentElement.scrollWidth <= innerWidth));
    if (dir) await page.screenshot({ path: path.join(dir, label + '.png') });
  };
  const button = (name) => page.getByRole('button', { name, exact: true });
  const consent = async (label, accept = true, viewer = page) => {
    const dialog = viewer.waitForEvent('dialog').then(async (d) => {
      if (accept) await d.accept();
      else await d.dismiss();
      return d.message();
    });
    const [message] = await Promise.all([dialog, viewer.getByRole('button', { name:label,exact:true }).click()]);
    return message;
  };
  const title = (name) => page.getByTitle(name, { exact: true });
  const jump = async (n) => {
    const input = page.getByLabel('跳转页码');
    await input.fill(String(n));
    await input.press('Enter');
    await page.locator('[data-pdf-page="' + n + '"] canvas').waitFor();
  };
  await page.addInitScript(() => {
    window.spoken = [];
    Object.defineProperty(window, 'speechSynthesis', {
      value: {
        getVoices() {
          return [{ name: '中文', voiceURI: 'test', localService: true, lang: 'zh-CN' }];
        },
        cancel() {
          window.current = null;
        },
        pause() {},
        resume() {},
        speak(u) {
          window.current = u;
          window.spoken.push(u.text);
        },
      },
    });
    window.SpeechSynthesisUtterance = class {
      constructor(t) {
        this.text = t;
      }
    };
  });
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
  await page.evaluate(async ({ key, cached }) => {
    const { api, libraryStorageKey } = await import('/src/api/client.ts');
    localStorage.setItem(libraryStorageKey('pdf-ocr-default'), 'local');
    if (!cached) return;
    // Without an optional model fixture, exercise a pre-existing, untagged
    // machine result on the scan. No recognition endpoint is substituted.
    const book = (await api.listBooks()).books.find((b) => b.bookKey === key);
    const { cacheScope, writeCache } = await import('/src/reader/pdfOcrCache.ts');
    await writeCache(cacheScope(book), 3, {
      title: 'sample',
      lines: [
        { text: 'READ THIS PAGE', box: [.11, .18, .74, .24] },
        { text: 'LOCAL READER', box: [.11, .305, .72, .365] },
      ],
    });
  }, { key, cached: !process.env.ANX_TEST_RAPIDOCR });
  await page.goto(reader);
  await page.locator('[data-pdf-page="1"] canvas').waitFor();
  await title('目录').click();
  await page.getByText('Chinese', { exact: true }).click();
  await page.locator('[data-pdf-page="2"] [data-pdf-offset]').first().waitFor();
  assert(ranges > 0);
  console.log('PASS byte ranges, page 1, outline to Chinese CID page 2');
  await snap('chinese');
  await title('搜索').click();
  await page.getByPlaceholder('输入页内关键词…').fill('中文检索');
  await page.locator('aside form button').click();
  await page.locator('aside button').filter({ hasText: '中文检索' }).click();
  await page.getByRole('dialog', { name: '原文预览' }).getByText('从此处阅读').click();
  await page.locator('[data-pdf-page="2"] canvas').waitFor();
  await page.locator('[data-pdf-offset]').filter({ hasText: '海上明月海上明月' }).waitFor();
  const selectRepeated = () => page.evaluate(() => {
    const span = [...document.querySelectorAll('[data-pdf-offset]')].find((e) =>
      e.textContent.includes('海上明月海上明月'),
    );
    if (!span) throw Error('Missing repeated text');
    const range = document.createRange();
    range.setStart(span.firstChild, 4);
    range.setEnd(span.firstChild, 8);
    const selection = getSelection();
    selection.removeAllRanges();
    selection.addRange(range);
    span.dispatchEvent(new MouseEvent('mouseup', { bubbles: true }));
  });
  await selectRepeated();
  await title('从选中处朗读').click();
  await page.waitForFunction(() => window.spoken[0]?.includes('海上明月海上明月'));
  assert.equal(await page.getByRole('group', {name:'PDF 选文操作'}).count(), 0);
  await title('朗读').click();
  await selectRepeated();
  await title('更多').click();
  await title('标记样式').click();
  await page.locator('[title^="高亮 ·"]').first().click();
  console.log('PASS text selection opens simulated speech at the chosen sentence');
  const notes = () =>
    page.evaluate(
      async (key) => (await (await import('/src/api/client.ts')).api.listBookNotes(key)).notes,
      key,
    );
  await eventually(async () => (await notes()).some((n) => n.cfi === 'pdf-sel:v1:p=2&s=4&e=8'));
  await page.locator('.anx-pdf-mark').first().waitFor();
  console.log('PASS in-book search and second identical quote at UTF-16 offsets 4..8');
  await title('顺时针旋转 90°').click();
  await page.locator('[data-main-rotation="90"] span').first().waitFor();
  await page.getByTestId('pdf-region-mode-btn').click();
  const box = await page.getByTestId('pdf-region-layer-2').boundingBox();
  await page.mouse.move(box.x + box.width * 0.2, box.y + box.height * 0.15);
  await page.mouse.down();
  await page.mouse.move(box.x + box.width * 0.8, box.y + box.height * 0.55, { steps: 10 });
  await page.mouse.up();
  await page.getByTestId('pdf-region-save-btn').click();
  await eventually(async () => (await notes()).some((n) => n.cfi.startsWith('pdf-rect:')));
  const region = (await notes()).find((n) => n.cfi.startsWith('pdf-rect:'));
  const r = region.cfi.split('&r=')[1].split(',').map(Number);
  assert(
    r.every((v, i) => Math.abs(v - [0.15, 0.2, 0.55, 0.8][i]) < 0.015),
    region.cfi,
  );
  await title('笔记与批注').click();
  await page.waitForFunction(() => document.querySelector('aside img[alt*="框选区域"]')?.naturalWidth > 0);
  await snap('notes');
  await button('关闭 PDF 面板').click();
  console.log('PASS rotated rectangle', region.cfi, 'and lazy thumbnail');
  await jump(3);
  await title('识别与校正').click();
  await page.getByLabel('PDF 校正文字').waitFor();
  const text = page.getByLabel('PDF 校正文字');
  assert.equal(await page.getByLabel('识别服务').inputValue(), 'rapid');
  await page.getByPlaceholder('1,3–5').fill('3');
  if (process.env.ANX_TEST_RAPIDOCR) {
    assert.equal(await text.inputValue(), '');
    assert.match(await consent('识别本页'), /RapidOCR.*第 3 页/);
    await page.getByText(/已识别 1 页/).waitFor();
    console.log('PASS real RapidOCR on the image-only page');
  } else {
    await page.getByRole('link', {name:'安装或检查 RapidOCR'}).waitFor();
    await button('重新识别本页').waitFor();
    assert(await button('重新识别本页').isDisabled());
    console.log('PASS pre-existing OCR cache with no local model');
  }
  assert((await text.inputValue()).includes('READ'));
  await button('关闭 PDF 面板').click();
  await page.locator('[aria-label^="识别行 · READ"]').first().click();
  await title('写想法').waitFor();
  assert.equal(await title('从选中处朗读').count(), 0);
  await snap('ocr-actions');
  const endHandle = page.getByLabel('调整识别选区终点');
  const handle = await endHandle.boundingBox();
  assert(handle);
  const line = await page.locator('[aria-label^="识别行 · READ"]').first().boundingBox();
  await page.mouse.move(handle.x + handle.width / 2, handle.y + handle.height / 2);
  await page.mouse.down();
  await page.mouse.move(line.x + line.width / 2, line.y + line.height * 0.22, { steps: 10 });
  await page.mouse.up();
  await page.waitForFunction(
    () =>
      document.querySelector('[aria-label="调整识别选区终点"]')?.getBoundingClientRect().top <
      document.querySelector('[aria-label^="识别行 · READ"]').getBoundingClientRect().bottom - 20,
  );
  console.log('PASS adjusting individual OCR characters with rotation');
  await title('标记').click();
  await eventually(async () => (await notes()).some(n => n.cfi.startsWith('pdf-rect:v1:p=3&') && n.content && n.type === 'highlight'));
  assert.equal(await endHandle.count(), 0);
  console.log('PASS OCR highlight uses a page 3 rectangle and has no offset-based narration');
  await page.locator('[aria-label^="识别行 · READ"]').first().click();
  await title('写想法').waitFor();
  await page.keyboard.press('Escape');
  await title('写想法').waitFor({ state: 'hidden' });
  await title('识别与校正').click();
  await delay(800);
  await page.reload();
  await page.locator('[data-pdf-page="3"] canvas').waitFor();
  await title('识别与校正').click();
  await page.waitForFunction(() =>
    document.querySelector('[aria-label="PDF 校正文字"]')?.value.includes('READ'),
  );
  console.log('PASS image-only page, tap on recognition line and cached OCR after reload');
  await page.evaluate(async () => {
    const { libraryStorageKey } = await import('/src/api/client.ts');
    const { adoptCache, cacheScope, cacheInventory, clearCache, readCache, writeCache } =
      await import('/src/reader/pdfOcrCache.ts');
    const legacy = { title:'Synthetic',bookKey:'md5:synthetic',fileMd5:'synthetic',fileSha256:'first' };
    const old = libraryStorageKey('pdf-ocr:' + legacy.bookKey);
    const otherLibrary = JSON.stringify(['pdf-ocr:other','another-library','another-generation']);
    const value = {lines:[{text:'fixture',box:[0,0,1,1]}]};
    await writeCache(old,1,value);
    await writeCache(otherLibrary,1,value);
    await adoptCache({...legacy,fileMd5:'changed'});
    if(await readCache(cacheScope(legacy),1)) throw Error('Rejected edition adopted a cache');
    await adoptCache(legacy);
    if(!(await readCache(cacheScope(legacy),1)) || await readCache(old,1)) throw Error('Cache migration failed');
    const next=cacheScope({...legacy,fileSha256:'next'});
    if(await readCache(next,1)) throw Error('Cache leaked into next edition');
    if((await cacheInventory()).some(e=>e.scope===otherLibrary)) throw Error('Cache inventory mixed libraries');
    await clearCache(cacheScope(legacy));
    if(!(await readCache(otherLibrary,1))) throw Error('Cross-library deletion');
    await clearCache(otherLibrary);
  });
  console.log('PASS prior cache migration guarded by file identity, edition and library isolation');
  await page.getByPlaceholder('1,3–5').fill('4-5');
  await page.getByText(/请输入 1 至 3 之间的页码/).waitFor();
  assert(await button('开始识别').isDisabled());
  await button('本页').click();
  const settings = async (count = 1) => {
    const [tab] = await Promise.all([
      page.waitForEvent('popup'),
      page.getByRole('link', {name:'文字识别设置'}).click(),
    ]);
    await tab.getByRole('heading', {name:'PDF 文字识别'}).waitFor();
    await tab.getByText('sample · ' + count + ' 页', { exact: false }).waitFor();
    return tab;
  };
  const setup = await settings();
  if (process.env.ANX_TEST_RAPIDOCR) {
    await setup.getByText(/RapidOCR 1.4.4.*已校验/).waitFor();
    assert.equal(await setup.getByLabel('默认识别方式').inputValue(), 'rapid');
    await page.waitForFunction(()=> document.querySelector('[aria-label="识别服务"]')?.value === 'rapid');
    assert.match(await consent('重新识别本页'), /RapidOCR/);
    await page.getByText(/已识别 1 页/).waitFor();
    assert((await text.inputValue()).includes('READ'));
    await button('框选区域').click();
    await page.getByLabel('下边界百分比').fill('28');
    assert.match(await consent('识别框选区域'), /第 3 页框选区域/);
    await button('框选区域').waitFor();
    assert((await text.inputValue()).includes('LOCAL'));
    await consent('删除模型',true,setup);
    await setup.getByText('已删除模型。').waitFor();
    let download = false;
    await setup.route('**/api/pdf/rapid', (route) => {
      if (route.request().method() === 'GET') return route.continue();
      download = true;
      return route.abort();
    });
    await consent('下载并校验模型', false, setup);
    assert.equal(download,false);
    assert((await text.inputValue()).includes('READ'));
    console.log('PASS real RapidOCR on synthetic scan, local preference, area merge, model deletion preserves page');
  }
  await setup.getByRole('button', {name:'配置并测试 MinerU'}).click();
  await setup.getByRole('button',{name:'保存 MinerU 设置'}).waitFor();
  await setup.close();
  await page.bringToFront();
  console.log('PASS OCR settings from reader, browser cache inventory, MinerU configuration and invalid range');
  // The fake endpoint never sees a book. Exercise explicit consent, durable
  // pause and the second confirmation on resume independently from the backend.
  const calls = [];
  await page.route('**/api/pdf/engines', (route) =>
    route.fulfill({ json: { engines: [{ name: 'vision', label: 'Local OCR fixture', scope: 'fixture' }] } }),
  );
  let release;
  const gate = new Promise((resolve) => {
    release = resolve;
  });
  await page.route('**/api/pdf/*/ocr/*', async (route) => {
    const body = route.request().postDataJSON();
    assert.equal(body.engine, 'vision');
    assert.equal(body.scope, 'fixture');
    calls.push(Number(new URL(route.request().url()).pathname.split('/').pop()));
    if (calls.length === 1) await gate;
    await route.fulfill({ json: { lines: [] } });
  });
  await page.reload();
  await page.locator('[data-pdf-page="3"] canvas').waitFor();
  await title('识别与校正').click();
  const install = page.getByRole('link', { name: '安装或检查 RapidOCR' });
  await install.waitFor();
  assert.equal(await page.getByLabel('识别服务').inputValue(), 'rapid');
  assert(await button('重新识别本页').isDisabled());
  assert((await text.inputValue()).includes('READ'));
  const [modelTab] = await Promise.all([page.waitForEvent('popup'), install.click()]);
  await modelTab.getByText(/RapidOCR 1.4.4.*未安装/).waitFor();
  const downloadButton = modelTab.getByRole('button', { name: '下载并校验模型' });
  await downloadButton.waitFor();
  assert.equal(await modelTab.getByLabel('默认识别方式').inputValue(), 'rapid');
  if (dir) await modelTab.screenshot({path: path.join(dir, 'ocr-install.png')});
  await modelTab.close();
  assert.deepEqual(calls, []);
  console.log('PASS missing RapidOCR links to install, leaves cached text readable and never switches to remote');
  await page.getByLabel('识别服务').selectOption('vision');
  await page.getByPlaceholder('1,3–5').fill('1-2');
  assert.match(await consent('开始识别'), /Local OCR fixture/);
  await eventually(async () => calls.length === 1);
  await page.getByRole('button', { name: /暂停 ·/ }).click();
  release();
  await button('继续识别').waitFor();
  await page.reload();
  await page.locator('[data-pdf-page="3"] canvas').waitFor();
  await title('识别与校正').click();
  await page.getByText(/待继续 · Local OCR fixture/).waitFor();
  assert.match(await consent('继续识别',false), /共 2 页，本次处理 1 页/);
  assert.deepEqual(calls, [1]);
  await consent('继续识别');
  await page.getByText(/未识别出文字 1 页/).waitFor();
  assert.deepEqual(calls, [1, 2]);
  // Resuming one remote batch never silently opts the next job into it.
  assert.equal(await page.getByLabel('识别服务').inputValue(), 'rapid');
  await page.getByLabel('识别服务').selectOption('vision');
  await button('全书').click();
  await button('开始识别').click();
  await page.getByText('已跳过 3 页，均已校正或识别完成。').waitFor();
  assert.deepEqual(calls, [1, 2]);
  console.log('PASS previously recognized blank pages skip batch upload');
  // Reset only the two blank fixtures for the following page-error scenario.
  await page.evaluate(async () => {
    const { cacheInventory, clearCache } = await import('/src/reader/pdfOcrCache.ts');
    const [{ scope }] = await cacheInventory();
    await clearCache(scope, 1);
    await clearCache(scope, 2);
  });
  await page.reload();
  await page.locator('[data-pdf-page="3"] canvas').waitFor();
  await title('识别与校正').click();
  await page.unroute('**/api/pdf/*/ocr/*');
  const retries = [];
  await page.route('**/api/pdf/*/ocr/*',async (route)=>{
    const n = Number(new URL(route.request().url()).pathname.split('/').pop());
    retries.push(n);
    if(retries.length===1) return route.fulfill({status:422,json:{error:'ocr_failed',message:'合成识别错误'}});
    return route.fulfill({json:{lines:[]}});
  });
  await page.getByLabel('识别服务').selectOption('vision');
  await button('全书').click();
  assert.match(await consent('开始识别'),/共 3 页，本次处理 2 页，跳过已校正或完整识别 1 页/);
  await button('重试失败页').waitFor();
  assert.deepEqual(retries,[1,2]);
  assert.match(await consent('重试失败页'),/共 3 页，本次处理 1 页/);
  await button('框选区域').waitFor();
  assert.deepEqual(retries,[1,2,1]);
  await page.unroute('**/api/pdf/*/ocr/*');
  console.log('PASS batch skips complete cache, continues after page error, retries only failed page with original total');
  const extracts=[];
  await page.route('**/api/pdf/*/ocr/3', async route=>{
    const body = route.request().postDataJSON();
    extracts.push(body);
    return route.fulfill({json:{text:body.extract==='formula'?'x^2 + y^2':'临时文字'}});
  });
  await button('框选区域').click();
  const preview=page.getByAltText('第 3 页框选原图');
  await preview.scrollIntoViewIfNeeded();
  await page.waitForFunction(()=>document.querySelector('img[alt="第 3 页框选原图"]')?.naturalWidth>0);
  const frame=await preview.boundingBox();
  await page.mouse.move(frame.x+frame.width*.12,frame.y+frame.height*.15);
  await page.mouse.down();
  await page.mouse.move(frame.x+frame.width*.80,frame.y+frame.height*.28,{steps:5});
  await page.mouse.up();
  await consent('提取公式',false);
  assert.equal(extracts.length,0);
  await consent('提取公式');
  await page.getByText('x^2 + y^2').waitFor();
  await consent('提取文字');
  await page.getByText('临时文字').waitFor();
  assert.deepEqual(extracts.map(e=>e.extract),['formula','text']);
  assert(extracts.every(e=>e.sha && e.area[3]<.30 && e.area[0]>.10 && !e.proofread));
  assert((await text.inputValue()).startsWith('READ'));
  await snap('ocr-region');
  await button('取消框选').click();
  await page.unroute('**/api/pdf/*/ocr/3');
  console.log('PASS pointer crop, decline then extract text and formula, page result untouched');
  await page.route('**/api/pdf/*/ocr/3', (route) => {
    const body = route.request().postDataJSON();
    assert.equal(body.engine, 'vision');
    assert.equal(body.area.length, 4);
    assert(body.area[3] - body.area[1] < 0.2);
    assert(body.proofread.includes('READ'));
    assert(!body.proofread.includes('LOCAL'));
    return route.fulfill({ json: { lines: [{ text: 'A suggestion', box: body.area }] } });
  });
  await page.getByAltText('第 1 行原图').waitFor();
  await button('下一行').click();
  assert((await page.getByLabel('本行文字').inputValue()).includes('LOCAL'));
  await button('上一行').click();
  await consent('AI 校对本行');
  await button('采用到草稿').waitFor();
  assert.equal(await page.locator('aside mark').count(),2);
  await snap('ocr-proof');
  assert((await text.inputValue()).startsWith('READ'));
  await button('采用到草稿').click();
  assert((await text.inputValue()).startsWith('A suggestion'));
  assert((await text.inputValue()).includes('LOCAL'));
  await page.unroute('**/api/pdf/*/ocr/3');
  console.log('PASS mock single-line proofread, no change until accepted, other line preserved');
  await page.unroute('**/api/pdf/engines');
  console.log('PASS mock vision OCR paused after page 1, reload, decline, confirm and finish page 2');
  await text.fill('校正稿海棠');
  await button('保存校正').click();
  await page.getByText('校正已保存').waitFor();
  const cleanup = await settings(3);
  await consent('清除本书缓存',true,cleanup);
  await cleanup.getByText('还没有机器识别缓存。').waitFor();
  await cleanup.close();
  await page.bringToFront();
  assert.equal(await text.inputValue(),'校正稿海棠');
  console.log('PASS clearing browser machine cache keeps the saved correction');
  await snap('ocr');
  await button('关闭 PDF 面板').click();
  await delay(800);
  await page.reload();
  await page.locator('[data-pdf-page="3"] canvas').waitFor();
  await title('搜索').click();
  await page.getByPlaceholder('输入页内关键词…').fill('校正稿');
  await page.locator('aside form button').click();
  await page.locator('aside button').filter({ hasText: '校正稿海棠' }).click();
  await page.getByRole('dialog', { name: '原文预览' }).getByText('从此处阅读').click();
  console.log('PASS cached OCR, edit, reload, progress and corrected text search');
  await title('朗读').click();
  await page.getByTestId('tts-play-btn').click();
  await page.waitForFunction(() => window.spoken[0] === '校正稿海棠');
  console.log('PASS corrected text sent to simulated speech');
  await title('朗读').click();
  await title('阅读设置').click();
  await button('设为默认').click();
  await page.getByText('已设为默认', { exact: true }).waitFor();
  await button('重排本页文字').click();
  await page.locator('article').getByText('校正稿海棠', { exact: true }).waitFor();
  await button('返回原页').click();
  console.log('PASS corrected page reflow');
  await page.evaluate(async (key) => {
    const { api, requestJson } = await import('/src/api/client.ts');
    const { id } = await requestJson('/api/pdf/' + encodeURIComponent(key) + '/corrections');
    await api.upsertReadingData('corrections', id + '/2', { lines: [] });
  }, key);
  await page.goto(reader + '?cfi=' + encodeURIComponent(region.cfi));
  await page.locator('[data-pdf-page="2"] [data-pdf-region-note]').waitFor();
  await title('朗读').click();
  await page.getByTestId('tts-play-btn').click();
  await page.waitForFunction(() => window.spoken[0]?.includes('海上明月海上明月'));
  await page.waitForFunction(() =>
    [...document.querySelectorAll('.anx-pdf-mark')].some((el) => el.style.outline),
  );
  await title('朗读').click();
  console.log('PASS empty correction falls back to native content with sentence highlight');
  await page.setViewportSize({ width: 1180, height: 800 });
  await title('切换单页/双页/连续滚动').click();
  await page.locator('[data-pdf-page="3"] canvas').waitFor();
  await page.locator('[data-pdf-page="2"] [data-main-rotation="90"] span').first().waitFor();
  await snap('spread');
  console.log('PASS region deep link, wide facing pages');
  await title('切换单页/双页/连续滚动').click();
  await jump(1);
  await delay(900);
  await page.locator('[data-pdf-page="1"] canvas').waitFor();
  await page.context().setOffline(true);
  await jump(2);
  await page.waitForFunction(async () => {
    const { outbox } = await import('/src/api/client.ts');
    return outbox.pending().some((p) => p.kind === 'progress' && p.body.lastReadPosition === 'epubcfi(/6/4)');
  });
  await page.goto('about:blank');
  await page.context().setOffline(false);
  await page.goto(reader);
  await page.locator('[data-pdf-page="2"] canvas').waitFor();
  await page.waitForFunction(async (key) => {
    const { outbox, requestJson } = await import('/src/api/client.ts');
    if (outbox.pending().some((p) => p.kind === 'progress')) return false;
    return (await requestJson('/api/books/' + encodeURIComponent(key))).lastReadPosition === 'epubcfi(/6/4)';
  }, key);
  console.log('PASS continuous pages, offline queue and reopening online');
  // The server test independently creates three concurrent CRDT heads.
  // Inject the same shape here to exercise selection and editing of a losing head.
  const correction = (text) => ({ lines: [{ text, box: [0, 0, 1, 1] }] });
  let merged;
  const bookId = 'a'.repeat(64);
  await page.route('**/api/pdf/*/corrections', (route) =>
    route.fulfill({
      json: {
        id: bookId,
        items: [
          {
            id: bookId + '/1',
            data: merged?.data ?? correction('初校甲'),
            hasConflict: !merged,
            revision: 'r1',
            versions: merged ? undefined : [correction('初校甲'), correction('初校乙'), null],
          },
        ],
      },
    }),
  );
  await page.route('**/api/pdf/*/resolve/1', (route) => {
    merged = route.request().postDataJSON();
    return route.fulfill({ json: { ok: true } });
  });
  await page.goto(reader + '?cfi=' + encodeURIComponent('epubcfi(/6/2)'));
  await page.locator('[data-pdf-page="1"] canvas').waitFor();
  await title('识别与校正').click();
  await button('选用版本 2').click();
  assert.equal(await text.inputValue(), '初校乙');
  await text.fill('初校乙合并');
  page.once('dialog', (d) => d.accept());
  await button('合并校正').click();
  await page.getByText('校正已保存').waitFor();
  assert.equal(merged.revision, 'r1');
  assert.equal(merged.data.lines[0].text, '初校乙合并');
  await page.unroute('**/api/pdf/*/corrections');
  await page.unroute('**/api/pdf/*/resolve/1');
  console.log('PASS mock correction UI selected second of three concurrent heads and submitted edited merge');
  if (process.env.PDF_TEST_PROTECTED === '1') {
    // Create a separate synthetic password-protected page. The password
    // must only reach PDF.js in this browser, never the temporary hub.
    const file = path.join(root, 'locked.pdf');
    const pdf = spawn('gs', [
      '-q',
      '-dBATCH',
      '-dNOPAUSE',
      '-sDEVICE=pdfwrite',
      '-dPermissions=-20',
      '-sOwnerPassword=fixture-owner',
      '-sUserPassword=fixture-reader',
      '-sOutputFile=' + file,
      '-c',
      '/Helvetica findfont 32 scalefont setfont 80 500 moveto (Protected fixture) show showpage',
    ]);
    assert.equal((await once(pdf, 'exit'))[0], 0);
    await page.goto(vite.resolvedUrls.local[0]);
    await page.waitForSelector('input[type=file]', { state: 'attached' });
    await page.locator('input[type=file]').first().setInputFiles(file);
    await page.getByText('locked', { exact: true }).first().waitFor();
    const protectedKey = await page.evaluate(async () => {
      const { api } = await import('/src/api/client.ts');
      return (await api.listBooks()).books.find((b) => b.title === 'locked').bookKey;
    });
    let leaked = false;
    page.on('request', (req) => {
      if (req.url().includes('fixture-reader') || req.postData()?.includes('fixture-reader')) leaked = true;
    });
    await page.goto(vite.resolvedUrls.local[0] + 'read/' + encodeURIComponent(protectedKey));
    await page.setViewportSize({ width: 320, height: 480 });
    const passwordInput = page.getByLabel('PDF 密码');
    await passwordInput.waitFor();
    assert(await page.locator('.anx-pdf header').isHidden());
    assert(await page.locator('.anx-pdf footer').isHidden());
    for (const control of [passwordInput, button('取消'), button('打开 PDF')]) {
      await control.click({ trial: true });
    }
    await passwordInput.fill('wrong');
    await button('打开 PDF').click();
    await page.getByText('密码不正确，请重试。').waitFor();
    await passwordInput.fill('fixture-reader');
    await button('打开 PDF').click();
    await page.locator('[data-pdf-offset]').filter({ hasText: 'Protected fixture' }).waitFor();
    await page.setViewportSize({ width: 1180, height: 800 });
    await title('识别与校正').click();
    await page.getByLabel('PDF 校正文字').waitFor();
    await page.getByText('此 PDF 不允许复制文字。').waitFor();
    assert.equal(await button('复制本页文字').count(),0);
    assert(await page.getByLabel('PDF 校正文字').evaluate(el =>
      !el.dispatchEvent(new Event('copy',{bubbles:true,cancelable:true}))));
    await button('关闭 PDF 面板').click();
    console.log('PASS PDF COPY restriction also covers correction text and OCR copy controls');
    await page.locator('[data-pdf-offset]').filter({ hasText: 'Protected fixture' }).evaluate(el => {
      const range = document.createRange();
      range.selectNodeContents(el);
      getSelection().removeAllRanges();
      getSelection().addRange(range);
      el.dispatchEvent(new MouseEvent('mouseup', { bubbles: true }));
    });
    await title('写想法').waitFor();
    assert.equal(await title('复制').count(), 0);
    assert(await page.locator('[data-pdf-offset]').first().evaluate(el => !el.dispatchEvent(new Event('copy', {bubbles:true,cancelable:true}))));
    await snap('protected-menu');
    await title('更多').click();
    await title('摘录分享卡').click();
    await button('下载 PNG').waitFor();
    assert.equal(await button('复制摘录文本').count(), 0);
    await snap('protected-card');
    assert.equal(leaked, false);
    console.log('PASS COPY restriction hides the action and cancels native copy');
    console.log('PASS password prompt, retry and browser-only opening');
  }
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
  for (const cmd of running)
    try {
      process.kill(-cmd.pid, 'SIGTERM');
    } catch {}
  await vite?.close();
  await rm(root, { recursive: true, force: true });
}

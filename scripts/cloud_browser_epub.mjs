// Run from the repository root. All servers, users, books and profiles are disposable.
import assert from 'node:assert/strict';
import { spawn, execFileSync } from 'node:child_process';
import fs from 'node:fs/promises';
import { join, resolve } from 'node:path';
import { tmpdir } from 'node:os';
import { createServer } from 'node:http';
import { once } from 'node:events';
import { setTimeout as delay } from 'node:timers/promises';
const playwright = await import(process.env.PLAYWRIGHT || 'playwright-core');
const engine = process.env.ENGINE === 'webkit' ? 'webkit' : 'chromium';
const driver = (playwright.default ?? playwright)[engine];
const root = process.cwd();
const web = join(root, 'web_client');
const { createServer: viteServer } = await import(join(web, 'node_modules/vite/dist/node/index.js'));
const dir = await fs.mkdtemp(join(tmpdir(), 'epub-check-'));
const out = resolve(process.env.EVIDENCE || dir);
await fs.mkdir(out, { recursive: true });
const host = '127.0.0.1';
const password = crypto.randomUUID();
const requests = [];
const upstream = createServer(async (req, res) => {
  let bytes = [];
  for await (const chunk of req) bytes.push(chunk);
  const body = JSON.parse(Buffer.concat(bytes));
  requests.push(body);
  res.setHeader('content-type', 'application/json');
  res.end(
    JSON.stringify(
      body.texts
        ? {
            translations: body.texts.map(
              (t) => '译文 · ' + t.replaceAll('Nora', body.glossary?.Nora || '诺拉'),
            ),
          }
        : { choices: [{ message: { role: 'assistant', content: '这是临时释义。' } }] },
    ),
  );
});
let dart, dev, browser, page;
async function poll(check, label) {
  for (let i = 0; i < (label === 'server ready' ? 1000 : 240); i++) {
    try {
      if (await check()) return;
    } catch {}
    await delay(120);
  }
  throw Error('Timed out: ' + label);
}
try {
  upstream.listen(0, host);
  await once(upstream, 'listening');
  const mock = 'http://' + host + ':' + upstream.address().port;
  const portServer = createServer();
  portServer.listen(0, host);
  await once(portServer, 'listening');
  const port = portServer.address().port;
  portServer.close();
  await once(portServer, 'close');
  const args = ['run', 'bin/server.dart', '--data-dir', join(dir, 'library')];
  const cwd = join(root, 'server');
  execFileSync('dart', [...args, 'init-auth', '--password', password], { cwd });
  dart = spawn('dart', [...args, 'serve', '--host', host, '--port', String(port)], {
    cwd,
    detached: true,
    stdio: ['ignore', 'ignore', 'inherit'],
  });
  const base = 'http://' + host + ':' + port;
  await poll(async () => (await fetch(base + '/api/health')).ok, 'server ready');
  dev = await viteServer({
    root: web,
    configFile: join(web, 'vite.config.ts'),
    cacheDir: join(dir, 'vite'),
    server: { host, port: 0, proxy: { '/api': { target: base, changeOrigin: false } }, hmr: false },
    logLevel: 'error',
  });
  await dev.listen();
  const url = 'http://' + host + ':' + dev.httpServer.address().port;
  browser = await driver.launch({
    executablePath: process.env.CHROME,
    args: engine === 'webkit' ? [] : ['--disable-gpu', '--no-sandbox'],
  });
  console.log(engine, browser.version());
  page = await browser.newPage({ viewport: { width: 390, height: 844 }, locale: 'zh-CN' });
  page.setDefaultTimeout(18000);
  page.on('pageerror', (e) => console.warn('PAGE ERROR', e.message));
  page.on('response', async (r) => {
    if (r.status() >= 400 && !r.url().includes('/auth/me'))
      console.log('HTTP', r.status(), r.url().split('?')[0], (await r.text().catch(() => '')).slice(0, 170));
  });
  page.on('dialog', (d) => d.accept());
  const api = async (fn, params = []) =>
    page.evaluate(
      async ([fn, params]) => {
        const { api } = await import('/src/api/client.ts');
        return await api[fn](...params);
      },
      [fn, params],
    );
  const screenshot = async (name) => {
    await delay(400);
    await page.screenshot({ path: join(out, name + '.png') });
  };
  const btn = (name) => page.getByRole('button', { name, exact: true });
  const title = (name) => page.getByTitle(name, { exact: true });
  const label = (name) => page.getByLabel(name, { exact: true });
  const get = async (expr) =>
    page.evaluate((expr) => {
      const w = document.querySelector('iframe').contentWindow,
        v = w.reader.view,
        r = v.renderer,
        c = r.getContents()[0],
        d = c.doc;
      return eval(expr);
    }, expr);
  const wait = async (expr) => poll(() => get(expr), expr);
  const clickBook = async (key) => {
    await page.goto(url + '/read/' + encodeURIComponent(key));
    await wait('d.body.innerText.includes("Nora") && v.lastLocation?.cfi');
    await delay(450);
  };
  const makeBook = (i) =>
    execFileSync('python3', [
      '-c',
      `
import zipfile,io,sys
buf=io.BytesIO()
with zipfile.ZipFile(buf,'w',compression=zipfile.ZIP_DEFLATED) as z:
 z.writestr('mimetype','application/epub+zip')
 z.writestr('META-INF/container.xml','<container version="1.0" xmlns="urn:oasis:names:tc:opendocument:xmlns:container"><rootfiles><rootfile full-path="content.opf" media-type="application/oebps-package+xml"/></rootfiles></container>')
 z.writestr('content.opf','<package xmlns="http://www.idpf.org/2007/opf" version="3.0" unique-identifier="id"><metadata xmlns:dc="http://purl.org/dc/elements/1.1/"><dc:title>山海来信'+sys.argv[1]+'</dc:title><dc:identifier id="id">demo'+sys.argv[1]+'</dc:identifier><dc:language>zh</dc:language></metadata><manifest><item id="nav" properties="nav" href="toc.xhtml" media-type="application/xhtml+xml"/><item id="a" href="a.xhtml" media-type="application/xhtml+xml"/><item id="b" href="b.xhtml" media-type="application/xhtml+xml"/><item id="img" href="img.jpg" media-type="image/jpeg"/></manifest><spine><itemref idref="a"/><itemref idref="b"/></spine></package>')
 start='<html xmlns="http://www.w3.org/1999/xhtml" xmlns:epub="http://www.idpf.org/2007/ops"><head><title>测试</title></head><body>'
 end='</body></html>'
 z.writestr('toc.xhtml',start+'<nav epub:type="toc"><ol><li><a href="a.xhtml">第一卷</a><ol><li><a href="a.xhtml#snow">第一章 雪</a></li></ol></li><li><a href="b.xhtml">第二章 山</a></li></ol></nav>'+end)
 z.writestr('a.xhtml',start+'<h1 id="snow">第一章 雪</h1><p id="quote">Nora saw snow. The river ran slowly.</p><p>晨光里的雪<a epub:type="noteref" href="#fn">[注]</a></p><img width="80" src="img.jpg"/><aside epub:type="footnote" id="fn"><p>这里是脚注，渡口在东边。</p></aside><p>标记甲</p>'+'<p>旧桥下的水顺流而下，沿着林间小路去看新雪。</p>'*14+end)
 z.writestr('b.xhtml',start+'<h1>第二章 山</h1><p>标记乙</p><p>雪山边的灯火</p>'+end)
 z.write('assets/images/bgimg/bg1.jpg','img.jpg')
sys.stdout.buffer.write(buf.getvalue())
`,
      String(i),
    ]);
  await page.route('**/*', (route) => {
    const u = new URL(route.request().url());
    return u.hostname === host || u.protocol === 'blob:' || u.protocol === 'data:'
      ? route.continue()
      : route.abort();
  });
  await page.goto(url);
  await page.locator('input[type=password]').fill(password);
  await page.locator('button[type=submit]').click();
  await poll(async () => (await api('me')).libraryId, 'login');
  await delay(380);
  await api('updateServicesConfig', [
    {
      ai: {
        activeProviderId: 'mock',
        providers: [{ id: 'mock', name: '模拟', protocol: 'openai', model: 'mock', baseUrl: mock + '/v1' }],
      },
      translate: { provider: 'custom', targetLang: 'zh-CN', baseUrl: mock + '/translate' },
    },
  ]);
  const keys = [];
  for (const i of [1, 2])
    keys.push(
      await page.evaluate(
        async ({ data, i }) => {
          const { api } = await import('/src/api/client.ts');
          return (
            await api.importBookFile(
              new File([Uint8Array.from(atob(data), (c) => c.charCodeAt(0))], '来信' + i + '.epub', {
                type: 'application/epub+zip',
              }),
            )
          ).bookKey;
        },
        { data: makeBook(i).toString('base64'), i },
      ),
    );
  await clickBook(keys[0]);
  assert.equal(requests.length, 0);
  await screenshot('01-reader');
  await title('聚焦阅读').click();
  await wait('!!v.shadowRoot.querySelector("#anx-reading-focus")');
  await get('v.shadowRoot.querySelector("[data-action=sentence]").click()');
  await screenshot('02-focus');
  await get('v.shadowRoot.querySelector("[data-action=close]").click()');
  await wait('!v.shadowRoot.querySelector("#anx-reading-focus")');
  await get('d.querySelector("a").click()');
  await wait('w.isFootNoteOpen() && w.document.querySelector("#footnote-dialog").style.display==="block"');
  await screenshot('03-footnote');
  await get('w.document.querySelector("#close-note").click()');
  await wait('!w.isFootNoteOpen()');
  await get('d.querySelector("img").click()');
  await btn('放大').click();
  await screenshot('04-image');
  await btn('关闭插图').click();
  console.log('PASS focus, sentence toggle, footnote, illustration zoom');
  await title('更多阅读操作').click();
  await button('添加书签').click();
  await delay(700);
  console.log(
    'Bookmark state',
    JSON.stringify((await api('listBookNotes', [keys[0]])).notes.map((n) => [n.cfi, n.type])),
    await get('v.lastLocation.cfi'),
    await get('w.__anxBookmark([v.lastLocation.cfi])'),
  );
  await poll(
    async () => (await api('listBookNotes', [keys[0]])).notes.some((n) => n.type === 'bookmark' && !n.isDeleted),
    'add bookmark',
  );
  await title('更多阅读操作').click();
  await button('移除书签').click();
  await poll(
    async () => (await api('listBookNotes', [keys[0]])).notes.filter((n) => !n.isDeleted).length === 0,
    'remove bookmark',
  );
  await title('排版与主题').click();
  await btn('羊皮纸').click();
  await page.locator('summary').getByText('文字、边距与分栏').click();
  await label('分栏').selectOption('1');
  await label('对齐').selectOption('center');
  await label('字重').press('ArrowRight');
  await wait(
    'r.getAttribute("max-column-count")==="1" && d.defaultView.getComputedStyle(d.querySelector("p")).textAlign==="center"',
  );
  await screenshot('05-typography');
  await page.getByText('自定义主题与背景', { exact: true }).click();
  await label('纸张背景').selectOption('assets:bg1.jpg');
  await wait('r.getAttribute("bgimg-url").includes("/reader-paper/bg1.jpg")');
  await btn('保存配色').click();
  await page
    .getByText(/云端配色 ·/)
    .first()
    .waitFor();
  await label('上传字体').setInputFiles('assets/fonts/SourceHanSerifSC-Regular.otf');
  await wait('Array.from(d.fonts).some(f=>f.status==="loaded"&&f.family.includes("SourceHan"))');
  await label('上传背景').setInputFiles('assets/images/bgimg/bg1.jpg');
  await wait('r.getAttribute("bgimg-url").includes("/api/assets/bgimg/")');
  await label('背景不透明度').press('ArrowLeft');
  await page.locator('summary').getByText('自定义 CSS').click();
  await label('自定义 CSS').fill('p { color: rgb(20, 85, 65) !important; }');
  await page.getByLabel('在此云库启用自定义 CSS', { exact: true }).check();
  await wait('d.defaultView.getComputedStyle(d.querySelector("p")).color==="rgb(20, 85, 65)"');
  await screenshot('06-style');
  await poll(
    async () =>
      await page.evaluate(async () => {
        const { requestJson } = await import('/src/api/client.ts');
        const { values } = await requestJson('/api/preferences/values/reading');
        return (
          values.customCSSEnabled === true && values.customCSS && values.bgimg && values.font && JSON.parse(values.readStyle).maxColumnCount === 1
        );
      }),
    'reading preferences persisted',
  );
  await btn('关闭排版').click();
  console.log(
    'PASS typography, real font and image upload, built-in paper, user theme, CSS shared preferences',
  );
  await title('目录与书签').click();
  await btn('分章设置').click();
  await btn('新建分章规则').click();
  await page.getByPlaceholder('规则名称').fill('标记分章');
  await page.getByPlaceholder('分章表达式').fill('^标记');
  await page.getByPlaceholder('每行一条标题样例').fill('标记甲\n第一章');
  await btn('测试样例').click();
  await page.getByText(/✓ 标记甲/).waitFor();
  await btn('保存规则').click();
  await btn('预览目录').click();
  await page.getByText('标记乙', { exact: true }).waitFor();
  await screenshot('07-chapters');
  await btn('应用到本书').click();
  await page.locator('aside').getByText('标记甲', { exact: true }).waitFor();
  await btn('替换规则').click();
  await btn('新增替换').click();
  assert.notEqual(await label('替换范围').inputValue(), '');
  await page.getByPlaceholder('查找内容').fill('Nora');
  await page.getByPlaceholder('替换为，留空即移除').fill('Nora（甲）');
  await btn('预览替换').click();
  await page.getByText(/匹配 1 段/).waitFor();
  await btn('保存规则').click();
  await wait('d.body.innerText.includes("Nora（甲）")');
  await btn('编辑').click();
  await page.getByPlaceholder('替换为，留空即移除').fill('Nora（测试）');
  await btn('保存规则').click();
  await wait('d.body.innerText.includes("Nora（测试）")');
  await screenshot('08-replacement');
  await btn('返回目录').click();
  await btn('关闭目录与书签').click();
  const glossary = async () => {
    await page.getByTestId('epub-translate-btn').click();
    await page.getByTestId('epub-glossary-btn').click();
  };
  await glossary();
  await page.getByPlaceholder('原文术语').fill('Nora');
  await page.getByPlaceholder('固定译名').fill('诺拉');
  await title('添加译名').click();
  await btn('编辑译名 Nora').click();
  await page.getByPlaceholder('固定译名').fill('诺拉女士');
  await title('保存译名').click();
  await page.getByText(/诺拉女士/).waitFor();
  await screenshot('09-glossary');
  await btn('关闭译名表').click();
  const setLanguage = (targetLang) =>
    api('updateServicesConfig', [
      { translate: { provider: 'custom', targetLang, baseUrl: mock + '/translate' } },
    ]);
  await setLanguage('en-US');
  await glossary();
  await page.getByText(/en-US/).first().waitFor();
  await page.getByText('暂无自定义译名').waitFor();
  await page.getByPlaceholder('原文术语').fill('Nora');
  await page.getByPlaceholder('固定译名').fill('Nora Smith');
  await title('添加译名').click();
  await btn('删除译名 Nora').waitFor();
  const glossaryIds = async () =>
    (await api('listReadingData', ['glossaries'])).items.map((item) => item.id).sort();
  assert.deepEqual(await glossaryIds(), [keys[0], keys[0] + '.en']);
  await btn('删除译名 Nora').click();
  await page.getByText('暂无自定义译名').waitFor();
  assert.deepEqual(await glossaryIds(), [keys[0]]);
  await btn('关闭译名表').click();
  await setLanguage('zh-CN');
  console.log('PASS distinct target-language glossary ids and final term deletion');
  await clickBook(keys[1]);
  assert(!(await get('d.body.innerText.includes("Nora（测试）")')));
  await title('目录与书签').click();
  await page.locator('aside').getByText('第一卷', { exact: true }).waitFor();
  await btn('关闭目录与书签').click();
  await glossary();
  await page.getByText('暂无自定义译名').waitFor();
  await btn('关闭译名表').click();
  await clickBook(keys[0]);
  await wait('d.body.innerText.includes("Nora（测试）")');
  assert.equal(requests.length, 0);
  console.log('PASS edited replacements, custom chapter preview, glossary rename and two books isolated');
  const select = async () => {
    await get(
      '(()=>{const range=d.createRange();const t=d.querySelector("#quote").firstChild;range.setStart(t,0);range.setEnd(t,4);const s=d.getSelection();s.removeAllRanges();s.addRange(range);d.dispatchEvent(new w.PointerEvent("pointerup",{bubbles:true}));})()',
    );
    await btn('解释').waitFor();
  };
  await select();
  await btn('整句').click();
  await wait('d.getSelection().toString().includes("saw snow")');
  await btn('撤销').click();
  await wait(
    'd.getSelection().toString().startsWith("Nora") && !d.getSelection().toString().includes("snow")',
  );
  await screenshot('10-selection');
  await btn('更多').click();
  await btn('标记样式').click();
  await title('高亮 · 晴空蓝').click();
  await poll(
    async () =>
      (await api('listBookNotes', [keys[0]])).notes.some(
        (n) => !n.isDeleted && n.type === 'highlight' && n.content === 'Nora' && n.cfi.startsWith('epubcfi('),
      ),
    'persist source-text highlight',
  );
  await select();
  await btn('解释').click();
  await page.getByText('这是临时释义。').waitFor();
  await btn('关闭结果').click();
  await select();
  await btn('翻译').click();
  await page.getByText('译文 · 诺拉女士', { exact: true }).waitFor();
  await btn('关闭结果').click();
  await page.getByTestId('epub-translate-btn').click();
  await label('窄屏上下对照').check();
  await page.getByTestId('epub-translate-mode-parallel').click();
  await wait('v.shadowRoot.querySelector("#anx-parallel")?.innerText.includes("诺拉女士")');
  await screenshot('11-parallel');
  await page.setViewportSize({ width: 1152, height: 770 });
  await wait('r.hasAttribute("parallel")');
  await screenshot('12-wide');
  await page.getByTestId('epub-translate-btn').click();
  await page.getByTestId('epub-translate-mode-off').click();
  await page.getByTestId('epub-translate-btn').click();
  await page.getByTestId('epub-translate-mode-sentence').click();
  await wait('d.querySelectorAll("#quote [data-anx-bilingual]").length===2');
  await screenshot('14-sentence');
  const menu = () => page.getByTestId('epub-translate-btn').click();
  const resume = () => label('本书下次打开时');
  await menu();
  await resume().selectOption('cached');
  await screenshot('16-resume');
  const prior = requests.length;
  await clickBook(keys[0]);
  await wait('d.querySelectorAll("#quote [data-anx-bilingual]").length===2');
  await menu();
  await btn('继续翻译未缓存内容').waitFor();
  assert.equal(requests.length, prior);
  await resume().selectOption('automatic');
  await page.getByTestId('epub-translate-mode-sentence').click();
  await wait('d.querySelectorAll("#quote [data-anx-bilingual]").length===2');
  await api('clearTranslateCache', [keys[0]]);
  await clickBook(keys[0]);
  await wait('d.querySelectorAll("#quote [data-anx-bilingual]").length===2');
  assert(requests.length > prior, 'confirmed auto-translation requests new content');
  await setLanguage('en-US');
  await delay(500);
  const oldCount = requests.length;
  await clickBook(keys[0]);
  await menu();
  await poll(
    async () => (await resume().inputValue()) === 'manual',
    'changed target revokes automatic translation',
  );
  assert.equal(requests.length, oldCount);
  await setLanguage('zh-CN');
  await btn('清除本书翻译缓存').click();
  await page.getByText('已清除本书翻译缓存。').waitFor();
  const cleared = await api('translateTexts', [{ bookKey: keys[0], texts: ['Nora'], cachedOnly: true }]);
  assert.deepEqual(cleared.translations, ['']);
  assert.equal(requests.length, oldCount);
  console.log(
    'PASS cache-only reopen without upstream, explicit auto-translation, changed target reset, per-book clear',
  );
  await menu();
  await page.getByTestId('epub-translate-mode-off').click();
  await wait('!d.querySelector("[data-anx-bilingual]")');
  console.log('PASS two translated sentences, restore original text');
  console.log('PASS live selection, explanation, glossary translation, parallel stacked and split');
  await title('目录与书签').click();
  await page.locator('aside').getByText('标记乙', { exact: true }).click();
  await wait('d.body.innerText.includes("标记乙") && v.lastLocation?.cfi?.includes("/6/4!")');
  const target = await get('v.lastLocation.cfi');
  await page.locator('aside').getByText('标记甲', { exact: true }).click();
  await wait('d.body.innerText.includes("标记甲")');
  await btn('关闭目录与书签').click();
  await delay(1800); // settle the last deliberate table-of-contents jump
  assert.notEqual(await get('v.lastLocation.cfi'), target);
  const other = await browser.newContext();
  const logged = await other.request.post(url + '/api/auth/login', {
    data: { password, mode: 'web' },
    headers: { 'X-Anx-Client': 'web', Origin: url },
  });
  assert(logged.ok(), await logged.text());
  const me = await api('me');
  const headers = {
    'X-Anx-Library': me.libraryId,
    'X-Anx-Generation': me.generation,
    'X-Anx-Client': 'web',
    Origin: url,
  };
  const bookUrl = url + '/api/books/' + encodeURIComponent(keys[0]);
  const remote = async () => {
    const response = await other.request.get(bookUrl, { headers });
    assert(response.ok(), await response.text());
    return response.json();
  };
  const before = await remote();
  // The chosen TOC anchor is a point inside the visible range, not its start.
  const local = before.lastReadPosition;
  assert.match(local, /^epubcfi\(\/6\/2!/);
  const inView = (cfi) => get('w.__anxBookmark([' + JSON.stringify(cfi) + '])');
  assert.equal(await inView(local), local);
  const writes = [];
  page.on('request', (r) => {
    if (r.method() === 'PATCH' && r.url() === bookUrl + '/progress') writes.push(r.postDataJSON());
  });
  const warning = page.locator('[data-reading-alert="warning"]');
  const details = page.getByRole('dialog', { name: '同步详情' });
  async function offer(lastReadPosition, readingPercentage, chapterTitle) {
    const here = await get('v.lastLocation.cfi');
    const viewport = await page.locator('iframe').boundingBox();
    const moved = await other.request.patch(bookUrl + '/progress', {
      data: { lastReadPosition, readingPercentage, chapterTitle },
      headers,
    });
    assert(moved.ok(), await moved.text());
    const result = await moved.json();
    assert.equal(result.lastReadPosition, lastReadPosition);
    await warning.waitFor();
    assert.equal(await get('v.lastLocation.cfi'), here, 'SSE must wait for a choice before moving');
    assert.deepEqual(
      await page.locator('iframe').boundingBox(),
      viewport,
      'the alert must not resize the book',
    );
    assert.equal(await page.getByText(/条待同步|立即跳转|保留当前位置|回到原位置/).count(), 0);
    assert.equal(await btn('跳转').count(), 0);
    return result;
  }
  async function choose(side) {
    await warning.click();
    if (side === 'local') {
      await details.getByRole('button', { name: /使用云端位置（91%）/ }).waitFor();
      await screenshot('13-remote-choices');
    }
    await details.getByRole('button', { name: side === 'cloud' ? /使用云端位置/ : /使用当前页面位置/ }).click();
    await details.waitFor({ state: 'hidden' });
    await warning.waitFor({ state: 'hidden' });
  }
  const firstOffer = await offer(target, 0.91, '标记乙');
  await screenshot('13-remote');
  await choose('local');
  assert.equal(writes.length, 1);
  assert.equal(writes[0].resolveProgressHlc, firstOffer.progressHlc);
  assert.equal(writes[0].lastReadPosition, local);
  assert.equal(writes[0].readingPercentage, before.readingPercentage);
  assert.equal((await remote()).lastReadPosition, local);
  await offer(target, 0.91, '标记乙');
  await choose('cloud');
  await wait('d.body.innerText.includes("标记乙")');
  await delay(1800);
  assert.equal(await inView(target), target);
  assert.equal((await remote()).lastReadPosition, target);
  assert.equal(writes.length, 1, 'choosing cloud must not echo the viewport start');
  await offer(local, before.readingPercentage, '标记甲');
  await choose('cloud');
  await wait('d.body.innerText.includes("标记甲")');
  await delay(1800);
  assert.equal(await inView(local), local);
  assert.equal(writes.length, 1);
  assert.equal((await remote()).lastReadPosition, local);
  await other.close();
  console.log('PASS independent browser SSE, explicit local and cloud choices, return without echo');
  await page.goto(url + '/read/' + encodeURIComponent(keys[0]) + '?cfi=b.xhtml&sha=stale');
  await page.getByText('原件版本已变化，无法按原引文定位。').waitFor();
  assert.equal(await page.locator('iframe').count(), 0);
  const book = await api('getBook', [keys[0]]);
  await page.goto(url + '/read/' + encodeURIComponent(keys[0]) + '?cfi=b.xhtml&sha=' + book.fileSha256);
  await wait('d.body.innerText.includes("标记乙")');
  console.log('PASS blocked wrong file version, opened matching chapter locator');
  await title('书内搜索').click();
  await page.getByPlaceholder('输入原文关键词…').fill('晨光');
  await btn('搜索').click();
  await page.locator('aside mark').first().waitFor();
  await screenshot('15-search');
  await page.locator('aside mark').first().click();
  await page.getByRole('dialog', { name: '原文预览' }).getByText('从此处阅读').click();
  await wait('d.body.innerText.includes("标记甲")');
  console.log('PASS persistent selection highlight, in-book search and jump to first chapter');
} catch (e) {
  if (page) {
    console.error((await page.locator('body').innerText()).slice(0, 1200));
    await page.screenshot({ path: join(out, 'debug.png') });
  }
  throw e;
} finally {
  await browser?.close();
  await dev?.close();
  upstream.closeAllConnections();
  upstream.close();
  if (dart?.pid)
    try {
      process.kill(-dart.pid, 'SIGTERM');
      await Promise.race([once(dart, 'exit'), delay(3000)]);
    } catch {}
  await fs.rm(dir, { recursive: true, force: true });
}

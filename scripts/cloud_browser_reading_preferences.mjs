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
  await submit(
    'reading-data/replacements/r2345',
    JSON.stringify({
      data: { find: 'Nor', replacement: 'Kai', book: null, regex: false, translation: false },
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
  let translationScope = 'a'.repeat(64);
  const cachedReads = [];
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
      // A local response replaces the translation service. A cache miss or
      // any real translation request remains a test failure.
      if (u.pathname === '/api/translate/profile')
        return route.fulfill({ json: {
          provider: 'custom', host: 'synthetic.invalid', model: '', available: true,
          scope: translationScope, destination: translationScope, sourceLang: 'en', targetLang: 'zh-CN',
        } });
      if (u.pathname === '/api/translate' && r.method() === 'POST') {
        const { texts, cachedOnly, scope } = r.postDataJSON();
        if (cachedOnly === true && scope === translationScope) {
          cachedReads.push(texts.length);
          return route.fulfill({ json: {
            translations: texts.map(() => '模拟缓存译文'), translation: '模拟缓存译文',
            cachedCount: texts.length, translatedCount: 0,
          } });
        }
      }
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
  if (process.env.PDF_PAPER === '1') {
    const { checkPdfPaper } = await import('./cloud_browser_pdf_paper.mjs');
    await checkPdfPaper({ page, url, out, submit });
    assert.deepEqual(errors, []);
  } else if (process.env.EPUB_PAPER === '1') {
    const { checkPaper } = await import('./cloud_browser_epub_paper.mjs');
    await checkPaper({ page, login: async () => (page = await login()), book, values, writes, images, out, submit });
    assert.deepEqual(errors, []);
  } else {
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
  await page.getByLabel('在此云库启用自定义 CSS', { exact: true }).check();
  await wait(page, { ink: 'rgb(48, 101, 9)' });
  await button('关闭排版').click();
  await wait(peer, { ...shared, ink: 'rgb(48, 101, 9)' });
  assert.deepEqual(writes, [['customCSSEnabled']]);
  console.log('PASS explicit safe CSS activation reaches another browser without a style snapshot');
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
  await page.getByLabel('启用 Nora', { exact: true }).check();
  await wait(page, { text: /诺拉|諾拉/ });
  await page.evaluate(async () => (await import('/src/api/cloudState.ts')).cloudState.flush());
  await wait(peer, { text: /诺拉|諾拉/, ink: 'rgb(48, 101, 9)' });
  // Both rules match the source, so reading the actual text distinguishes
  // a restored execution order from two saved checkboxes in the wrong order.
  await page.getByLabel('启用 Nor', { exact: true }).check();
  if (await button('上移 Nor').isEnabled()) await button('上移 Nor').click();
  else {
    await button('下移 Nor').click();
    await wait(page, { text: /诺拉|諾拉/ });
    await button('上移 Nor').click();
  }
  await wait(page, { text: /Kaia/ });
  await page.evaluate(async () => (await import('/src/api/cloudState.ts')).cloudState.flush());
  await wait(peer, { text: /Kaia/ });
  // Open the same edition in a brand new browser profile after the writer
  // has been closed. The new reader must never need the old profile's store.
  await page.context().close();
  page = await login();
  await page.goto(book);
  await wait(page, { text: /Kaia/, ink: 'rgb(48, 101, 9)' });
  await title('目录与书签').click();
  await button('分章设置').click();
  await page.getByText('当前目录 · 合成分章').waitFor();
  await shot('rules');
  await button('替换规则').click();
  await button('下移 Nor').click();
  await wait(page, { text: /诺拉|諾拉/ });
  await wait(peer, { text: /诺拉|諾拉/ });
  await button('返回目录').click();
  await button('关闭目录与书签').click();
  console.log('PASS new profile restores replacement order in the rendered text and applied outline after the writer closes');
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
  await wait(peer, { ink: 'rgb(95, 10, 5)', family: /system-ui/, image: 'bg1.jpg' });
  await page.context().setOffline(false);
  await page.reload();
  await wait(page, {
    ink: 'rgb(95, 10, 5)',
    image: 'bg1.jpg',
    family: /system-ui/,
    background: 'rgb(233, 242, 250)',
    text: /诺拉|諾拉/,
  });
  await shot('reconnected');
  assert.deepEqual(writes, [['customCSSEnabled'], ['bgimg', 'font', 'customCSS', 'readTheme']]);
  assert.deepEqual(errors, []);
  console.log(
    'PASS reconnect receives updated safe CSS, day image and font, keeping enabled replacement',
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
  assert.deepEqual(writes.slice(2), [['interfaceFont'], ['interfaceFont']]);
  assert.deepEqual(errors, []);
  console.log(
    'PASS custom interface font uploaded, applied to the other profile’s toolbar, persisted on reload and fell back after removal without changing the book font or location',
  );
  // A stale browser should neither decide the visual preferences nor promote
  // its old values to the library. System motion also has no write access.
  const settings = url + '/settings?section=appearance';
  const saves = async (group, field, value, change) => {
    const response = peer.waitForResponse(
      (r) => r.request().method() === 'PATCH' && new URL(r.url()).pathname === '/api/preferences/' + group,
    );
    await change();
    assert.equal((await (await response).json()).values[field], value);
  };
  const motion = (p) => p.getByLabel('减少动画', { exact: true });
  const labels = (p) => p.getByLabel('选文操作标签', { exact: true });
  const cover = (p) => p.getByLabel('网格封面宽度', { exact: true });
  await peer.evaluate(async () => {
    const { libraryStorageKey } = await import('/src/api/client.ts');
    localStorage.setItem(libraryStorageKey('bookCoverWidth'), '260');
    localStorage.setItem(
      libraryStorageKey('anx.web.appearance.v1'),
      JSON.stringify({ reduceMotion: true, showActionLabels: false, eInk: true }),
    );
  });
  await peer.emulateMedia({ reducedMotion: 'reduce' });
  await peer.reload();
  await peer.waitForFunction(() => document.documentElement.dataset.reduceMotion === 'true');
  await cover(peer).waitFor();
  assert.equal(await cover(peer).inputValue(), '120');
  assert.equal(await motion(peer).isChecked(), false);
  assert.equal(await labels(peer).isChecked(), true);
  assert.deepEqual(writes.slice(4), []);
  await saves('appearance', 'showActionLabels', false, () => labels(peer).uncheck());
  await saves('appearance', 'reduceMotion', true, () => motion(peer).check());
  await saves('shelf', 'bookCoverWidth', 130, () => cover(peer).press('ArrowRight'));
  await page.waitForFunction(() => document.documentElement.dataset.reduceMotion === 'true');
  await peer.context().close();
  await page.context().close();
  page = await login();
  await page.waitForFunction(() =>
    Array.from(document.querySelectorAll('[style]')).some((el) => el.style.gridTemplateColumns.includes('130px')),
  );
  await page.goto(settings);
  await page.waitForFunction(() => document.querySelector('[aria-label="网格封面宽度"]')?.value === '130');
  assert.equal(await motion(page).isChecked(), true);
  assert.equal(await labels(page).isChecked(), false);
  await shot('shared-appearance');
  assert.deepEqual(writes.slice(4), [['showActionLabels'], ['reduceMotion'], ['bookCoverWidth']]);
  assert.deepEqual(errors, []);
  console.log('PASS saved cover width, action labels and reduced motion in a clean browser, ignoring stale local values and preserving explicit choices under system motion');
  const chooseTab = async (section) => page.goto(url + '/settings?section=' + section);
  const flushState = () => page.evaluate(async () => (await import('/src/api/cloudState.ts')).cloudState.flush());
  const enginePicker = () => page.getByLabel('默认词典或搜索引擎', { exact: true });
  const mark = () => page.getByLabel('自动标记选文', { exact: true });
  const autoTranslation = () => page.getByLabel('自动翻译选文', { exact: true });
  const limit = () => page.getByLabel('浏览器音频缓存上限', { exact: true });
  const openStorage = async () => {
    await chooseTab('storage');
    if (!await limit().isVisible()) await page.getByText('云库空间与阅读缓存', { exact: true }).click();
    await limit().waitFor();
  };
  await chooseTab('translation');
  await page.getByLabel('词典名称', { exact: true }).fill('测试词典');
  await page.getByLabel('地址模板', { exact: true }).fill('https://dictionary.invalid/?q={query}');
  await button('添加并设为默认').click();
  const dictionary = await enginePicker().inputValue();
  assert.match(dictionary, /^custom-/);
  page.once('dialog', (d) => void d.accept());
  await mark().check();
  page.once('dialog', (d) => void d.accept());
  await autoTranslation().click();
  await page.waitForFunction(() => Array.from(document.querySelectorAll('label')).some(
    (label) => label.innerText.includes('自动翻译选文') && label.querySelector('input')?.checked,
  ));
  await flushState();
  await openStorage();
  page.once('dialog', (d) => void d.accept());
  await limit().selectOption('2');
  await flushState();
  const openSpeech = async (hasVoice) => {
    await page.addInitScript((available) => {
      const voices = available ? [{ voiceURI: 'synthetic', name: '会话甲', lang: 'zh-CN', localService: true }] : [];
      const synth = Object.assign(new EventTarget(), { getVoices: () => voices, cancel() {} });
      Object.defineProperty(window, 'speechSynthesis', { value: synth });
    }, hasVoice);
    await page.goto(book);
    await wait(page, { text: /诺拉|諾拉/ });
    await title('TTS 语音朗读').click();
    const bar = page.getByTestId('tts-control-bar');
    await bar.getByLabel('朗读引擎').selectOption('browser');
    return [bar.getByLabel('系统音色', { exact: true }), bar.getByLabel('音量', { exact: true })];
  };
  const [voice, volume] = await openSpeech(true);
  await voice.selectOption('synthetic');
  await volume.press('ArrowLeft');
  assert.equal(await volume.inputValue(), '0.95');
  await flushState();
  await page.context().close();
  page = await login();
  await chooseTab('translation');
  assert.equal(await enginePicker().inputValue(), dictionary);
  assert.equal(await mark().isChecked(), true);
  assert.equal(await autoTranslation().isChecked(), true);
  await openStorage();
  assert.equal(await limit().inputValue(), '2');
  const [missingVoice, restoredVolume] = await openSpeech(false);
  assert.equal(await missingVoice.inputValue(), 'synthetic');
  assert.match(await missingVoice.locator('option:checked').innerText(), /暂用系统默认音色/);
  assert.equal(await restoredVolume.inputValue(), '0.95');
  await shot('missing-voice');
  assert.deepEqual(errors, []);
  console.log('PASS custom dictionary, selection marking, audio memory limit and volume in a new browser without the original system voice');
  await title('TTS 语音朗读').click();
  const translateMenu = () => page.getByTestId('epub-translate-btn').click();
  const resume = () => page.getByLabel('本书下次打开时', { exact: true });
  const translated = async () => page.waitForFunction(() =>
    document.querySelector('iframe')?.contentWindow.reader?.view?.shadowRoot
      ?.querySelector('#anx-parallel')?.innerText.includes('模拟缓存译文'),
  );
  await translateMenu();
  await resume().selectOption('cached');
  await page.getByTestId('epub-translate-mode-parallel').click();
  await translated();
  await flushState();
  const count = cachedReads.length;
  assert(count > 0);
  await page.context().close();
  page = await login();
  await page.goto(book);
  await translated();
  assert(cachedReads.length > count);
  await translateMenu();
  await button('继续翻译未缓存内容').waitFor();
  assert.equal(await resume().inputValue(), 'cached');
  await page.getByTestId('epub-translate-mode-parallel').getByText('本书偏好').waitFor();
  await shot('shared-cached-translation');
  const previous = cachedReads.length;
  translationScope = 'b'.repeat(64);
  await page.reload();
  await wait(page, { text: /诺拉|諾拉/ });
  await translateMenu();
  await page.getByTestId('translation-destination').waitFor();
  assert.equal(await resume().inputValue(), 'manual');
  assert.equal(cachedReads.length, previous);
  await chooseTab('translation');
  await page.getByText('选文翻译服务已变更或不可用，自动翻译已关闭。', { exact: true }).waitFor();
  assert.equal(await autoTranslation().isChecked(), false);
  assert.equal(await mark().isChecked(), true);
  await flushState();
  assert.deepEqual(errors, []);
  console.log('PASS cache-only translations reopened with the saved layout and no external sends, changed service revokes both grants without changing mark preferences');
  const progress = () => page.evaluate(async (key) => {
    const { api } = await import('/src/api/client.ts');
    const book = await api.getBook(key);
    return [book.lastReadPosition, book.readingPercentage];
  }, key);
  const reference = () => page.locator('iframe').nth(1);
  const openReference = async () => {
    await page.goto(book);
    await wait(page, { text: /诺拉|諾拉/ });
    await title('并排阅读').click();
    await page.getByRole('button', { name: /对照本书/ }).click();
    await page.waitForFunction(() => document.querySelectorAll('iframe')[1]?.contentWindow.reader?.view?.lastLocation?.cfi);
  };
  const formal = await progress();
  await openReference();
  await title('参考下一页').click();
  await page.waitForFunction(() =>
    document.querySelectorAll('iframe')[1]?.contentWindow.reader?.view?.lastLocation?.cfi?.startsWith('epubcfi(/6/4'),
  );
  const target = await reference().evaluate((f) => f.contentWindow.reader.view.lastLocation.cfi);
  await flushState();
  await title('结束并排阅读').click();
  await page.context().close();
  page = await login();
  await openReference();
  await page.waitForFunction(async (cfi) => {
    const w = document.querySelectorAll('iframe')[1].contentWindow;
    return (await w.__anxBookmark([cfi])) === cfi;
  }, target);
  await shot('reference-position');
  assert.deepEqual(await progress(), formal);
  assert.deepEqual(errors, []);
  console.log('PASS another browser reopens the reference on chapter two, independently of formal reading progress');
  }
} catch (error) {
  if (page && !page.isClosed()) {
    console.error((await page.locator('body').innerText()).slice(-1800), errors);
    await page.screenshot({ path: join(out, 'failure.png') }).catch(() => {});
  }
  throw error;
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

// Run from the repository root with CHROME and PLAYWRIGHT_CORE set to local
// binaries/modules. Imports a synthetic CID PDF into an ephemeral loopback hub.
import { pinPdfToolbar, pdfTool, setPdfLayout } from './cloud_browser_pdf_tools.mjs';
import { spawn } from 'node:child_process';
import { once } from 'node:events';
import { copyFile, mkdir, mkdtemp, rm } from 'node:fs/promises';
import { tmpdir } from 'node:os';
import path from 'node:path';
import http from 'node:http';
import assert from 'node:assert/strict';
import { setTimeout as delay } from 'node:timers/promises';
import { createServer } from '../web_client/node_modules/vite/dist/node/index.js';
const engine = process.env.ENGINE === 'webkit' ? 'webkit' : 'chromium';
const driver = await import(process.env.PLAYWRIGHT_CORE || 'playwright-core');
const root = await mkdtemp(path.join(tmpdir(), 'anx-cloud-pdf-'));
const password = crypto.randomUUID();
const running = new Set();
const host = '127.0.0.1';
const dir = process.env.EVIDENCE;
let vite, browser, page, model;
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
  if (dir) await mkdir(dir, { recursive: true });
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
  browser = await (driver.default ?? driver)[engine].launch({
    executablePath: process.env.CHROME,
    headless: true,
    args:
      engine === 'webkit'
        ? []
        : [
            '--no-sandbox',
            '--disable-dev-shm-usage',
            '--disable-gpu',
            '--host-resolver-rules=MAP * ~NOTFOUND, EXCLUDE 127.0.0.1',
          ],
  });
  console.log(engine, browser.version());
  page = await browser.newPage({ viewport: { width: 390, height: 844 } });
  page.setDefaultTimeout(12000);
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
    const [message] = await Promise.all([
      dialog,
      viewer.getByRole('button', { name: label, exact: true }).click(),
    ]);
    return message;
  };
  const title = (name) => page.getByTitle(name, { exact: true });
  const jump = async (n) => {
    await pinPdfToolbar(page);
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
  // A loopback-only model exercises the real OCR and review API, including its
  // image renderer and consent check. No documents or prompts leave this host.
  const requests = [];
  let pauseNext = false,
    release;
  let ocrCount = 0;
  model = http
    .createServer(async (req, res) => {
      let buf = '';
      req.setEncoding('utf8');
      for await (const part of req) buf += part;
      const body = JSON.parse(buf);
      const content = body.messages.at(-1).content;
      const prompt = Array.isArray(content) ? content.map((p) => p.text || '').join('') : content;
      assert(JSON.stringify(content).includes('data:image/png;base64,'));
      let result;
      if (prompt.includes('Supplied numbered lines: ')) {
        const lines = JSON.parse(prompt.split('Supplied numbered lines: ').at(-1));
        result = JSON.stringify({
          lineCount: lines.length,
          suspectedOmissionOrMisalignment: false,
          changes: lines.map((before, i) => ({ line: i + 1, before, after: before + '!' })),
        });
      } else if (prompt.includes('JSON array')) {
        const index = ++ocrCount + (process.env.ANX_TEST_RAPIDOCR ? 1 : 0);
        result = JSON.stringify(
          index === 1
            ? [
                { text: 'READ THIS PAGE', box: [110, 181, 740, 240] },
                { text: 'LOCAL READER', box: [110, 305, 720, 365] },
              ]
            : index === 2
              ? []
              : [
                  { text: '海上明月海上明月', box: [62, 88, 465, 129] },
                  // Deliberately different from the synthetic native layer.
                  { text: '机器识别正文', box: [62, 181, 417, 223] },
                ],
        );
      } else if (prompt.includes('LaTeX')) result = 'x^2 + y^2';
      else if (prompt.includes('Markdown table')) result = '| a | b |';
      else result = '临时文字';
      if (pauseNext) {
        pauseNext = false;
        const gate = new Promise((r) => {
          release = r;
        });
        requests.push('pause');
        await gate;
      } else requests.push('request');
      res.setHeader('content-type', 'application/json');
      res.end(JSON.stringify({ choices: [{ message: { content: result } }] }));
    })
    .listen(0, host);
  await once(model, 'listening');
  await page.evaluate(async (port) => {
    const { requestJson } = await import('/src/api/client.ts');
    await requestJson('/api/services/config', {
      method: 'PUT',
      body: JSON.stringify({
        ai: {
          providers: [
            {
              id: 'proof',
              model: 'Fixture vision',
              baseUrl: 'http://127.0.0.1:' + port + '/v1',
              apiKey: 'fixture',
            },
          ],
          routes: { ocr: { id: 'proof', model: 'Fixture vision' } },
        },
      }),
    });
  }, model.address().port);
  await page.goto(reader);
  await page.locator('[data-pdf-page="1"] canvas').waitFor();
  await pinPdfToolbar(page);
  await title('目录与书签').click();
  await page.getByText('Chinese', { exact: true }).click();
  await page.locator('[data-pdf-page="2"] [data-pdf-offset]').first().waitFor();
  assert(ranges > 0);
  console.log('PASS byte ranges, page 1, outline to Chinese CID page 2');
  await snap('chinese');
  await pdfTool(page, '书内搜索');
  await page.getByLabel('书内关键词').fill('中文检索');
  await page.locator('aside form button').click();
  await page.locator('aside button').filter({ hasText: '中文检索' }).click();
  await page.getByRole('dialog', { name: '原文预览' }).getByText('从此处阅读').click();
  await page.locator('[data-pdf-page="2"] canvas').waitFor();
  await page.locator('[data-pdf-offset]').filter({ hasText: '海上明月海上明月' }).waitFor();
  const selectRepeated = () =>
    page.evaluate(() => {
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
  await title('更多').click();
  await title('从选中处朗读').click();
  await page.waitForFunction(() => window.spoken[0]?.includes('海上明月海上明月'));
  assert.equal(await page.getByRole('group', { name: 'PDF 选文操作' }).count(), 0);
  await pdfTool(page, '朗读');
  await selectRepeated();
  await title('更多').click();
  await title('标记样式').click();
  await page.locator('[title^="高亮 ·"]').first().click();
  console.log('PASS text selection opens simulated speech at the chosen sentence');
  const notes = () =>
    page.evaluate(async (key) => (await (await import('/src/api/client.ts')).api.listBookNotes(key)).notes, key);
  await eventually(async () => (await notes()).some((n) => n.cfi === 'pdf-sel:v1:p=2&s=4&e=8'));
  await page.locator('.anx-pdf-mark').first().waitFor();
  console.log('PASS in-book search and second identical quote at UTF-16 offsets 4..8');
  await pdfTool(page, '顺时针旋转 90°');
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
  await pdfTool(page, '笔记与想法');
  await page.waitForFunction(() => document.querySelector('aside img[alt*="框选区域"]')?.naturalWidth > 0);
  await snap('notes');
  await button('关闭 PDF 面板').click();
  console.log('PASS rotated rectangle', region.cfi, 'and lazy thumbnail');
  await jump(3);
  await pdfTool(page, '识别与校正');
  const text = page.getByLabel('PDF 本页文字');
  const select = page.getByLabel('识别服务', { exact: true });
  await select.waitFor();
  assert.equal(await select.inputValue(), 'rapid');
  const settings = async () => {
    const configure = page.getByRole('link', { name: '去配置', exact: true });
    let tab;
    if (process.env.ANX_TEST_RAPIDOCR) {
      await page.getByLabel('识别服务', { exact: true }).locator('option', { hasText: /RapidOCR · 云库/ }).waitFor({ state: 'attached' });
      assert.equal(await configure.count(), 0);
      tab = await page.context().newPage();
      await tab.goto(new URL('/settings?section=ocr', page.url()).href);
    } else {
      [tab] = await Promise.all([page.waitForEvent('popup'), configure.click()]);
    }
    await tab.getByLabel('RapidOCR 识别线程').waitFor();
    return tab;
  };
  const setup = await settings();
  assert.equal(await setup.getByLabel('RapidOCR 识别线程').inputValue(), '1');
  await setup.getByLabel('RapidOCR 识别线程').selectOption('4');
  await setup.getByText(/RapidOCR 已设为 4/).waitFor();
  await setup.reload();
  await setup.waitForFunction(() => document.querySelector('[aria-label="RapidOCR 识别线程"]')?.value === '4');
  await setup.getByRole('button', { name: '配置并测试 MinerU' }).click();
  await setup.getByRole('button', { name: '保存 MinerU 设置' }).waitFor();
  await setup.close();
  await page.bringToFront();
  console.log('PASS RapidOCR 1 to 4, cloud reload, MinerU configuration');
  await page.getByLabel('识别范围', { exact: true }).selectOption('range');
  await page.getByLabel('指定页码', { exact: true }).fill('0,3-4');
  assert(await button('识别指定页码').isDisabled());
  await page.getByLabel('识别范围', { exact: true }).selectOption('page');
  if (process.env.ANX_TEST_RAPIDOCR) {
    assert.match(await consent('识别本页'), /RapidOCR.*第 3 页/);
    await page.getByText(/已识别 1 页/).waitFor();
  } else {
    assert(await button('识别本页').isDisabled());
    await select.selectOption('vision');
    assert.match(await consent('识别本页', false), /3 页.*整页图像/);
    assert.equal(requests.length, 0);
    await consent('识别本页');
  }
  await page.waitForFunction(() => document.querySelector('[aria-label="PDF 本页文字"]')?.value.includes('READ'));
  console.log('PASS new cloud OCR, correct engine, confirmation before any external request');
  await button('关闭 PDF 面板').click();
  const recognized = page.locator('[aria-label^="识别行 · READ"]').first();
  await recognized.click();
  assert.equal(await title('写想法').count(), 0);
  const line = await recognized.boundingBox();
  await page.mouse.move(line.x + line.width / 2, line.y + 1);
  await page.mouse.down();
  await page.mouse.move(line.x + line.width / 2, line.y + line.height * .8, { steps: 10 });
  await page.mouse.up();
  await title('写想法').waitFor();
  assert.equal(await title('从选中处朗读').count(), 0);
  await snap('ocr-actions');
  const endHandle = page.getByLabel('调整识别选区终点');
  const handle = await endHandle.boundingBox();
  assert(handle);
  await page.mouse.move(handle.x + handle.width / 2, handle.y + handle.height / 2);
  await page.mouse.down();
  await page.mouse.move(line.x + line.width / 2, line.y + line.height * 0.22, { steps: 10 });
  await page.mouse.up();
  await title('标记').click();
  await eventually(async () =>
    (await notes()).some((n) => n.cfi.startsWith('pdf-rect:v1:p=3&') && n.content && n.type === 'highlight'),
  );
  console.log('PASS selecting rotated OCR text, adjusting endpoint and marking page 3');
  await pdfTool(page, '识别与校正');
  const snapshot = () =>
    page.evaluate(async (key) => {
      const { requestJson } = await import('/src/api/client.ts');
      return requestJson('/api/pdf/' + encodeURIComponent(key) + '/corrections');
    }, key);
  assert.equal(await page.getByAltText('第 3 页框选原图').count(), 0);
  const prior = (await snapshot()).recognition;
  await select.selectOption('vision');
  await page.locator('summary').filter({ hasText: '框选提取' }).click();
  const preview = page.getByAltText('第 3 页框选原图');
  await page.waitForFunction(() => document.querySelector('img[alt="第 3 页框选原图"]')?.naturalWidth > 0);
  await preview.scrollIntoViewIfNeeded();
  const frame = await preview.boundingBox();
  await page.mouse.move(frame.x + frame.width * 0.12, frame.y + frame.height * 0.15);
  await page.mouse.down();
  await page.mouse.move(frame.x + frame.width * 0.8, frame.y + frame.height * 0.28, { steps: 5 });
  await page.mouse.up();
  const initRequests = requests.length;
  await button('提取公式').waitFor();
  await consent('提取公式', false);
  assert.equal(requests.length, initRequests);
  for (const [cmd, result] of [
    ['提取公式', 'x^2 + y^2'],
    ['提取表格', '| a | b |'],
    ['提取文字', '临时文字'],
  ]) {
    await consent(cmd);
    await page.locator('aside pre').filter({ hasText: result }).waitFor();
  }
  assert.deepEqual((await snapshot()).recognition, prior);
  assert((await text.inputValue()).startsWith('READ'));
  await snap('ocr-region');
  const countBefore = requests.length;
  await button('带入 AI 对话').click();
  await page
    .getByText(/临时文字/)
    .first()
    .waitFor();
  assert.equal(requests.length, countBefore);
  console.log(
    'PASS temporary crop with all three outputs, transfer to AI as quote without sending, OCR untouched',
  );
  await page.reload();
  await page.locator('[data-pdf-page="3"] canvas').waitFor();
  await pdfTool(page, '识别与校正');
  await text.waitFor();
  assert((await text.inputValue()).startsWith('READ'));
  await select.selectOption('vision');
  await page.getByLabel('识别范围', { exact: true }).selectOption('all');
  const resumeCount = requests.length;
  pauseNext = true;
  assert.match(await consent('识别全书'), /共 3 页，本次处理 2 页/);
  await eventually(async () => requests.length === resumeCount + 1);
  await page.getByRole('button', { name: /暂停 ·/ }).click();
  release();
  await button('继续识别').waitFor();
  await page.reload();
  await page.locator('[data-pdf-page="3"] canvas').waitFor();
  await pdfTool(page, '识别与校正');
  assert.match(await consent('继续识别', false), /共 3 页，本次处理 1 页/);
  assert.equal(requests.length, resumeCount + 1);
  await consent('继续识别');
  await page.getByText(/已识别 1 页/).waitFor();
  assert.equal(requests.length, resumeCount + 2);
  assert.equal((await snapshot()).recognition.pages.length, 3);
  assert(!('preferOcr' in (await snapshot()).recognition));
  assert.equal(await page.getByLabel('本书优先使用识别文字').count(), 0);
  await select.selectOption('vision');
  await page.getByLabel('识别范围', { exact: true }).selectOption('all');
  await button('识别全书').click();
  await page.getByText(/已跳过 3 页/).waitFor();
  assert.equal(requests.length, resumeCount + 2);
  console.log('PASS pause/reload and explicit continuation, blank page skipped, native layer not skipped');
  await page.setViewportSize({ width: 1280, height: 840 });
  await jump(2);
  await page.waitForFunction(() =>
    document.querySelector('[aria-label="PDF 本页文字"]')?.value.includes('机器识别正文'),
  );
  await page.getByLabel('识别行 · 机器识别正文', { exact: true }).waitFor();
  assert(await page.locator('[data-pdf-offset]').filter({ hasText: '中文检索第三节' }).isHidden());
  await jump(3);
  await page.waitForFunction(() => document.querySelector('[aria-label="PDF 本页文字"]')?.value.includes('READ'));
  console.log('PASS complete OCR replaces existing native text in the panel and selection layer');
  await button('对照校正').click();
  const proof = page.getByRole('dialog', { name: '对照校正' });
  const inside = (name) => proof.getByRole('button', { name, exact: true });
  await inside('编辑整页').waitFor();
  await snap('original');
  const before = await page.getByLabel('跳转页码').inputValue();
  await inside('AI 校对').click();
  await proof.getByLabel('校对范围').selectOption('all');
  const beforeProof = requests.length;
  const proofRefs = [];
  page.on('request', (req) => {
    if (req.method() !== 'POST' || !req.url().includes('/ocr/')) return;
    const ref = req.postDataJSON()?.proofPage;
    if (ref) proofRefs.push(ref);
  });
  assert.match(await consent('开始 AI 校对', false), /共 2 页.*待识别/s);
  assert.equal(requests.length, beforeProof);
  await inside('AI 校对').click();
  await consent('开始 AI 校对');
  await inside('采纳待处理建议（4）').waitFor();
  assert.equal(requests.length, beforeProof + 2);
  assert.equal(proofRefs.length, 2);
  assert(proofRefs.every((ref) => ref.source.startsWith('ocr:') && !('base' in ref) && !('boxes' in ref)));
  await proof.locator('article').first().waitFor();
  await snap('proof-differences');
  const row = (p, i) => proof.locator('[data-row="' + p + '-' + i + '"]');
  await row(2, 0).getByRole('button', { name: '不采纳', exact: true }).click();
  await row(2, 1).getByRole('button', { name: '修改', exact: true }).click();
  await row(2, 1).locator('textarea').fill('手改保留');
  await row(2, 1).locator('textarea').blur();
  await row(2, 1).getByRole('button', { name: '采纳', exact: true }).click();
  await row(2, 1).getByRole('button', { name: '不采纳', exact: true }).click();
  await row(2, 1).getByText('手改保留', { exact: true }).waitFor();
  await row(3, 0).getByRole('button', { name: '对照第 3 页 · 第 1 行' }).click();
  await proof.locator('canvas[aria-label="PDF 原页 3"]').waitFor();
  await inside('采纳待处理建议（2）').waitFor();
  await inside('采纳待处理建议（2）').click();
  await inside('保存校正（2 页）').waitFor();
  await proof.getByText(/已采纳 1 页的待处理建议/).waitFor();
  await proof.locator('article[data-row="3-0"][data-selected=true]').waitFor();
  assert.equal((await snapshot()).items.length, 0);
  await page.setViewportSize({ width: 390, height: 844 });
  const selectedInView = () =>
    page.waitForFunction(
      () => {
        const list = document.querySelector('.pdf-review-list');
        const card = list?.querySelector('[data-selected=true]');
        const box = list?.getBoundingClientRect();
        const item = card?.getBoundingClientRect();
        const mark = document.querySelector('[data-proof-line="0"].is-active')?.getBoundingClientRect();
        const viewer = document.querySelector('.pdf-proof-viewport')?.getBoundingClientRect();
        return (
          item &&
          card.dataset.row === '3-0' &&
          item.top < box.bottom - 25 &&
          item.bottom > box.top + 25 &&
          mark &&
          mark.top >= viewer.top - 1 &&
          mark.bottom <= viewer.bottom + 1
        );
      },
      null,
      { timeout: 3500 },
    );
  await selectedInView();
  await snap('proof-mobile');
  await page.setViewportSize({ width: 320, height: 550 });
  await page.evaluate(
    () => new Promise((resolve) => requestAnimationFrame(() => requestAnimationFrame(() => resolve()))),
  );
  await selectedInView();
  await snap('proof-small');
  assert(await proof.evaluate((node) => node.scrollWidth <= node.clientWidth));
  await page.keyboard.press('Escape');
  await proof.waitFor({ state: 'hidden' });
  assert.equal(await page.getByLabel('跳转页码').inputValue(), before);
  console.log(
    'PASS diff-only scroll, reject, hand edit, bulk accept, narrow resize and Escape returns to reading position',
  );
  const originalPage = page;
  page = await browser.newPage({ viewport: { width: 1250, height: 820 } });
  page.setDefaultTimeout(13000);
  await page.goto(vite.resolvedUrls.local[0]);
  const login = page.locator('input[type=password]');
  await login.fill(password);
  await login.press('Enter');
  await page.waitForSelector('input[type=file]', { state: 'attached' });
  await page.goto(reader);
  await page.locator('[data-pdf-page="3"] canvas').waitFor();
  await pdfTool(page, '识别与校正');
  await button('对照校正').click();
  await button('保存校正（2 页）').waitFor();
  await page.getByText('手改保留', { exact: true }).waitFor();
  const batchSaves = [];
  page.on('request', (req) => {
    if (req.url().includes('/review?') && req.method() === 'POST') batchSaves.push(req.postDataJSON());
  });
  await button('保存校正（2 页）').click();
  await page.getByText(/已保存 2 页校正/).waitFor();
  assert.equal(batchSaves.length, 1);
  assert.equal(batchSaves[0].pages.length, 2);
  const saved = (await snapshot()).items;
  assert.equal(saved.length, 2);
  const savedLines = (n) => saved.find((v) => v.id.endsWith('/' + n)).data.lines.map((line) => line.text);
  assert.deepEqual(savedLines(2), ['海上明月海上明月', '手改保留']);
  assert.deepEqual(savedLines(3), ['READ THIS PAGE!', 'LOCAL READER!']);
  await snap('saved-fresh-browser');
  await button('返回阅读').click();
  // Temporary extraction also works on a protected (corrected) page.
  const protectedBefore = await snapshot();
  const pick = page.locator('summary').filter({ hasText: '框选提取' });
  await pick.click();
  const area = page.getByAltText('第 3 页框选原图');
  await page.waitForFunction(() => document.querySelector('img[alt="第 3 页框选原图"]')?.naturalWidth > 0);
  await area.scrollIntoViewIfNeeded();
  const image = await area.boundingBox();
  await page.mouse.move(image.x + image.width * 0.1, image.y + image.height * 0.18);
  await page.mouse.down();
  await page.mouse.move(image.x + image.width * 0.8, image.y + image.height * 0.35, { steps: 5 });
  await page.mouse.up();
  await page.getByLabel('识别服务', { exact: true }).selectOption('vision');
  await consent('提取表格');
  await page.locator('aside pre').filter({ hasText: '| a | b |' }).waitFor();
  assert.deepEqual(await snapshot(), protectedBefore);
  assert(await button('重新识别本页').isDisabled());
  await pick.click();
  console.log('PASS crop from a corrected page does not change any recognition or correction');
  await consent('撤销本页校正');
  await page.getByText('已撤销本页校正。').waitFor();
  assert.equal(await page.getByLabel('PDF 本页文字').inputValue(), 'READ THIS PAGE\nLOCAL READER');
  await button('对照校正').click();
  await button('编辑整页').click();
  await page.getByLabel('编辑整页文字').fill('校正稿海棠');
  await button('保存校正（1 页）').click();
  await page.getByText(/已保存 1 页校正/).waitFor();
  await button('返回阅读').click();
  await consent('清除全书机器识别结果');
  await page.getByText(/已清除本书识别结果/).waitFor();
  assert.equal((await snapshot()).recognition.pages.length, 0);
  console.log(
    'PASS second authenticated browser loads decisions, saves 2 pages once, undo and edit, clearing machine text preserves corrections',
  );
  await page.close();
  page = originalPage;
  await page.bringToFront();
  await page.setViewportSize({ width: 390, height: 844 });
  await page.reload();
  await page.locator('[data-pdf-page="3"] canvas').waitFor();
  await pdfTool(page, '识别与校正');
  assert.equal(await text.inputValue(), '校正稿海棠');
  await snap('ocr');

  await button('关闭 PDF 面板').click();
  await delay(800);
  await page.reload();
  await page.locator('[data-pdf-page="3"] canvas').waitFor();
  await pdfTool(page, '书内搜索');
  await page.getByLabel('书内关键词').fill('校正稿');
  await page.locator('aside form button').click();
  await page.locator('aside button').filter({ hasText: '校正稿海棠' }).click();
  await page.getByRole('dialog', { name: '原文预览' }).getByText('从此处阅读').click();
  console.log('PASS cached OCR, edit, reload, progress and corrected text search');
  await pdfTool(page, '朗读');
  await page.getByTestId('tts-play-btn').click();
  await page.waitForFunction(() => window.spoken[0] === '校正稿海棠');
  console.log('PASS corrected text sent to simulated speech');
  await pdfTool(page, '朗读');
  await pdfTool(page, '阅读设置');
  await button('设为默认').click();
  await page.getByText('已设为默认', { exact: true }).waitFor();
  await button('重排本页文字').click();
  await page.locator('article').getByText('校正稿海棠', { exact: true }).waitFor();
  await button('返回原页').click();
  console.log('PASS corrected page reflow');
  await page.evaluate(async (key) => {
    const { api, requestJson } = await import('/src/api/client.ts');
    const { id } = await requestJson('/api/pdf/' + encodeURIComponent(key) + '/corrections');
    const item = (await requestJson('/api/pdf/' + encodeURIComponent(key) + '/corrections')).items.find(
      (item) => item.id === id + '/2',
    );
    await api.upsertReadingData('corrections', id + '/2', { lines: [] }, item.revision);
  }, key);
  await page.goto(reader + '?cfi=' + encodeURIComponent(region.cfi));
  await page.locator('[data-pdf-page="2"] [data-pdf-region-note]').waitFor();
  await pdfTool(page, '朗读');
  await page.getByTestId('tts-play-btn').click();
  await page.waitForFunction(() => window.spoken[0]?.includes('海上明月海上明月'));
  await page.waitForFunction(() => [...document.querySelectorAll('.anx-pdf-mark')].some((el) => el.style.outline));
  await pdfTool(page, '朗读');
  console.log('PASS empty correction falls back to native content with sentence highlight');
  await page.setViewportSize({ width: 1180, height: 800 });
  await setPdfLayout(page, 'double');
  await page.locator('[data-pdf-page="3"] canvas').waitFor();
  await page.locator('[data-pdf-page="2"] [data-main-rotation="90"] span').first().waitFor();
  await snap('spread');
  console.log('PASS region deep link, wide facing pages');
  await setPdfLayout(page, 'scroll');
  // Wait for a confirmed cloud save, not a fixed delay after mounting a
  // nearby canvas in the virtualized continuous reader.
  const progress = page.waitForResponse(
    (response) =>
      response.url().endsWith('/progress') &&
      response.request().method() === 'PATCH' &&
      response.request().postDataJSON().lastReadPosition === 'epubcfi(/6/2)' &&
      response.ok(),
  );
  await jump(1);
  assert.equal((await (await progress).json()).lastReadPosition, 'epubcfi(/6/2)');
  await page.locator('[data-pdf-page="1"] canvas').waitFor();
  await page.context().setOffline(true);
  await button('重新连接').waitFor();
  assert.equal(await page.locator('[data-pdf-viewport]').count(), 0);
  await page.goto('about:blank');
  await page.context().setOffline(false);
  await page.goto(reader);
  await page.locator('[data-pdf-page="1"] canvas').waitFor();
  await pinPdfToolbar(page);
  assert.equal(await page.getByLabel('跳转页码').inputValue(), '1');
  console.log('PASS continuous pages, offline pause and reopening the confirmed cloud position');
  // The server test independently creates three concurrent CRDT heads.
  // Inject the same shape here to exercise selection and editing of a losing head.
  const correction = (text) => ({ lines: [{ text, box: [0, 0, 1, 1] }] });
  let merged;
  const bookId = 'a'.repeat(64);
  await page.route('**/api/pdf/*/corrections**', (route) =>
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
  await pdfTool(page, '识别与校正');
  await button('选用版本 2').click();
  const legacy = page.getByLabel('PDF 校正文字');
  assert.equal(await legacy.inputValue(), '初校乙');
  await legacy.fill('初校乙合并');
  page.once('dialog', (d) => d.accept());
  await button('合并校正').click();
  await page.getByText('校正已保存。').waitFor();
  assert.equal(merged.revision, 'r1');
  assert.equal(merged.data.lines[0].text, '初校乙合并');
  await page.unroute('**/api/pdf/*/corrections**');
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
    await pdfTool(page, '识别与校正');
    await page.getByLabel('PDF 本页文字').waitFor();
    await page.getByText('此 PDF 不允许复制文字。').waitFor();
    assert.equal(await button('复制本页文字').count(), 0);
    assert(
      await page
        .getByLabel('PDF 本页文字')
        .evaluate((el) => !el.dispatchEvent(new Event('copy', { bubbles: true, cancelable: true }))),
    );
    // Closing a wide sidebar resizes the canvas. PDF.js replaces the text
    // spans asynchronously. Query and dispatch in the same document task:
    // an ElementHandle to a detached span cannot bubble to the reader.
    const copyGuard = () =>
      page.evaluate(() => {
        const field = document.querySelector('.anx-pdf-viewport [data-pdf-offset]');
        if (!field) return null;
        const event = new Event('copy', { bubbles: true, cancelable: true });
        field.dispatchEvent(event);
        return event.defaultPrevented;
      });
    const textReady = () =>
      page.waitForFunction(() => {
        const frame = document.querySelector('.anx-pdf-viewport');
        const paper = frame?.querySelector('[data-pdf-page] canvas');
        const span = frame?.querySelector('[data-pdf-offset]');
        return (
          span?.textContent === 'Protected fixture' &&
          Math.abs(paper.getBoundingClientRect().width - (frame.clientWidth - 32)) < 2 &&
          span.getBoundingClientRect().width > 0
        );
      });
    await textReady();
    assert.equal(await copyGuard(), true);
    await button('关闭 PDF 面板').click();
    console.log('PASS PDF COPY restriction also covers correction text and OCR copy controls');
    await textReady();
    await page.evaluate(() => {
      const el = document.querySelector('.anx-pdf-viewport [data-pdf-offset]');
      if (!el?.isConnected) throw Error('Expected the current text layer');
      const range = document.createRange();
      range.selectNodeContents(el);
      getSelection().removeAllRanges();
      getSelection().addRange(range);
      el.dispatchEvent(new MouseEvent('mouseup', { bubbles: true }));
    });
    await title('写想法').waitFor();
    assert.equal(await title('复制').count(), 0);
    assert.equal(await copyGuard(), true);
    await snap('protected-menu');
    await title('更多').click();
    await title('摘录卡').click();
    await button('下载 PNG').waitFor();
    assert.equal(await button('复制摘录文本').count(), 0);
    await snap('protected-card');
    assert.equal(leaked, false);
    console.log('PASS COPY restriction hides the action and cancels native copy');
    console.log('PASS password prompt, retry and browser-only opening');
  }
  if (process.env.PDF_TEST_LONG === '1') {
    // Create 300 synthetic draft pages in a separate book. The single UI
    // action must save every page, without sending model or image requests.
    const file = path.join(root, 'long.pdf');
    await run('test/pdf_fixture.dart', file, '300');
    await page.goto(vite.resolvedUrls.local[0]);
    await page.waitForSelector('input[type=file]', { state: 'attached' });
    await page.locator('input[type=file]').first().setInputFiles(file);
    await page.getByText('long', { exact: true }).first().waitFor();
    const start = requests.length;
    const book = await page.evaluate(async () => {
      const { api, requestJson } = await import('/src/api/client.ts');
      const book = (await api.listBooks()).books.find((b) => b.title === 'long');
      for (let n = 1; n <= 300; n++) {
        const url = '/api/pdf/' + encodeURIComponent(book.bookKey) + '/review/' + n + '?sha=' + book.fileSha256;
        await requestJson(url, {
          method: 'PUT',
          body: JSON.stringify({
            source: 'native',
            revision: '',
            base: n === 1 ? '' : n === 3 ? 'READ THIS PAGE\nLOCAL READER' : '海上明月海上明月\n中文检索第三节',
            text: '已校正页 ' + n,
            choices: {},
          }),
        });
      }
      return book;
    });
    const chunks = [];
    page.on('request', (req) => {
      if (req.method() === 'POST' && req.url().includes('/review?') && req.postDataJSON().action === 'save')
        chunks.push(req.postDataJSON().pages.length);
    });
    await page.setViewportSize({ width: 1280, height: 840 });
    await page.goto(vite.resolvedUrls.local[0] + 'read/' + encodeURIComponent(book.bookKey));
    await page.locator('[data-pdf-page="1"] canvas').waitFor();
    await pdfTool(page, '识别与校正');
    await button('对照校正').click();
    await button('保存校正（300 页）').waitFor();
    await snap('proof-300-before');
    await button('保存校正（300 页）').click();
    await page.getByText('已保存 300 页校正。', { exact: true }).waitFor();
    assert.deepEqual(chunks, [64, 64, 64, 64, 44]);
    const verified = await page.evaluate(async (b) => {
      const { requestJson } = await import('/src/api/client.ts');
      const url = '/api/pdf/' + encodeURIComponent(b.bookKey);
      const review = await requestJson(url + '/review?sha=' + b.fileSha256);
      const { items } = await requestJson(url + '/corrections?sha=' + b.fileSha256);
      return (
        review.items.length === 0 &&
        items.length === 300 &&
        items.every((item) => item.data.lines[0].text === '已校正页 ' + Number(item.id.split('/').at(-1)))
      );
    }, book);
    assert(verified);
    assert.equal(requests.length, start);
    await snap('proof-300-after');
    console.log(
      'PASS 300 synthetic page drafts, one Save click, batches 64/64/64/64/44, all 300 persisted, no model calls',
    );
    await button('返回阅读').click();
    await button('关闭 PDF 面板').click();
    await pinPdfToolbar(page);
    await pdfTool(page, '阅读设置');
    const layout = page.locator('[data-pdf-tool="layout"]');
    assert.equal(await layout.inputValue(), 'single');
    const spreadSaved = page.waitForResponse(
      (r) =>
        r.url().includes('/preferences?sha=') &&
        r.request().method() === 'PATCH' &&
        r.request().postDataJSON().patch?.viewMode === 'facingPages' &&
        r.ok(),
    );
    await layout.selectOption('double');
    await spreadSaved;
    assert.equal(await layout.inputValue(), 'double');
    await button('关闭 PDF 面板').click();
    const recorded = page.waitForResponse(
      (r) =>
        r.url().endsWith('/progress') &&
        r.request().method() === 'PATCH' &&
        r.request().postDataJSON().lastReadPosition === 'epubcfi(/6/84)' &&
        r.ok(),
    );
    await jump(42);
    await recorded;
    await pdfTool(page, '放大');
    const scale = await title('恢复原始比例').innerText();
    assert.match(scale, /^\d+%$/);
    const moves = [];
    page.on('request', (r) => {
      if (r.url().endsWith('/progress') && r.method() === 'PATCH') moves.push(r.postDataJSON().lastReadPosition);
    });
    await pdfTool(page, '识别与校正');
    const sheet = page.locator('.anx-pdf-viewport');
    const originalOffset = await sheet.evaluate((node) => {
      node.scrollTo({ left: 236, top: 118, behavior: 'instant' });
      return [node.scrollLeft, node.scrollTop];
    });
    assert(originalOffset[0] > 100 || originalOffset[1] > 40);
    await page.getByRole('group', { name: '选择原页' }).getByRole('button', { name: '第 43 页' }).click();
    await button('对照校正').click();
    await page.locator('canvas[aria-label="PDF 原页 43"]').waitFor();
    await page.getByLabel('校对页码').fill('200');
    await page.getByLabel('校对页码').press('Enter');
    const page200 = page.locator('canvas[aria-label="PDF 原页 200"]');
    await page200.waitFor();
    await button('放大原页').click();
    await page.locator('.pdf-proof-zoom').getByText('125%').waitFor();
    await page.setViewportSize({ width: 390, height: 844 });
    await page200.waitFor();
    await page.setViewportSize({ width: 1280, height: 840 });
    await page200.waitFor();
    await page.getByRole('dialog', { name: '对照校正' }).getByRole('button', { name: '放大原页' }).focus();
    await page.keyboard.press('ArrowRight');
    await page.keyboard.press('+');
    await page.keyboard.press('Escape');
    await page.getByRole('dialog', { name: '对照校正' }).waitFor({ state: 'hidden' });
    assert.deepEqual(await sheet.evaluate((node) => [node.scrollLeft, node.scrollTop]), originalOffset);
    await button('关闭 PDF 面板').click();
    await pinPdfToolbar(page);
    await page.locator('[data-pdf-page="42"] canvas').waitFor();
    await page.locator('[data-pdf-page="43"] canvas').waitFor();
    assert.equal(await page.getByLabel('跳转页码').inputValue(), '42');
    assert.equal(await title('恢复原始比例').innerText(), scale);
    assert(moves.every((position) => position === 'epubcfi(/6/84)'));
    await snap('proof-reading-return');
    console.log(
      'PASS double page 42/43, proof of 43 → 200, independent zoom, narrow/wide resize, ESC restores spread, pan and reading zoom without moving cloud progress',
    );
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
  model?.closeAllConnections();
  model?.close();
  await browser?.close();
  for (const cmd of running)
    try {
      process.kill(-cmd.pid, 'SIGTERM');
    } catch {}
  await vite?.close();
  await rm(root, { recursive: true, force: true });
}

// Run at the 2.1 repo root. All instances, libraries and accounts are temporary.
import assert from 'node:assert/strict';
import { execFileSync, spawn } from 'node:child_process';
import fs from 'node:fs/promises';
import { once } from 'node:events';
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
const dir = await fs.mkdtemp(path.join(work, 'anx-chat-references-'));
const host = '127.0.0.1';
const password = crypto.randomUUID();
const serverDir = path.join(root, 'server');
const args = ['bin/server.dart', '--data-dir', dir];
let server, browser, vite, page, upstream;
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
  const p = await port(),
    address = 'http://' + host + ':' + p;
  server = spawn('dart', [...args, 'serve', '--host', host, '--port', String(p)], {
    cwd: serverDir,
    detached: true,
    stdio: 'ignore',
  });
  await wait(async () => (await fetch(address + '/api/health')).ok, 120000);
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
  page.on('response', async (res) => {
    const { pathname } = new URL(res.url());
    if (pathname.startsWith('/api/ai/') && (!res.ok() || process.env.DETAIL))
      console.log(res.status(), pathname, res.ok() ? '' : (await res.text().catch(() => '')).slice(0, 100));
  });
  page.on('requestfailed', (req) => {
    if (req.url().includes('/api/ai/chat/stream')) errors.push(req.failure().errorText);
  });
  page.on('pageerror', (e) => {
    errors.push(e.message);
    console.error(e.message);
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
  const tab = (name) => nav.getByRole('link', { name, exact: true }).click();
  await page.goto(url);
  await page.locator('input[type=password]').waitFor();

  await page.locator('input[type=password]').fill(password);
  await page.locator('form button[type=submit]').click();
  await nav.waitFor();
  assert.equal(await nav.getByRole('link').count(), 5);
  assert.deepEqual((await read('preferences/values/appearance')).values, {});
  console.log('PASS empty library login and no default write');

  const hits = [];
  upstream = http.createServer(async (req, res) => {
    const chunks = [];
    for await (const chunk of req) chunks.push(chunk);
    const data = JSON.parse(Buffer.concat(chunks).toString());
    hits.push(data);
    const message = {
      role: 'assistant',
      content: data.messages[0]?.content?.includes('阅读摘要')
        ? '早先的简短摘要'
        : '合成答复第' + hits.length + '次',
    };
    res.setHeader('content-type', 'application/json; charset=utf-8');
    res.end(JSON.stringify({ choices: [{ message }] }));
  });
  upstream.listen(0, host);
  await once(upstream, 'listening');
  await api(
    'PUT',
    'services/config',
    {
      ai: {
        activeProviderId: 'test',
        providers: [
          {
            id: 'test',
            name: '本地模拟',
            model: 'dialog',
            protocol: 'openai',
            baseUrl: 'http://127.0.0.1:' + upstream.address().port + '/v1',
          },
        ],
      },
    },
    headers,
  );
  const pdf = path.join(dir, 'sample.pdf');
  execFileSync('dart', ['server/test/pdf_fixture.dart', pdf]);
  const upload = await fetch(address + '/api/books/import', {
    method: 'POST',
    headers: { ...headers, 'x-filename': 'sample.pdf' },
    body: await fs.readFile(pdf),
  });
  assert(upload.ok, 'pdf import');
  const key = (await upload.json()).bookKey;
  await api(
    'POST',
    'books/' + encodeURIComponent(key) + '/notes',
    {
      type: 'thought',
      cfi: 'pdf-sel:v1:p=2&s=8&e=12',
      content: '中文检索',
      chapter: '另一个标注',
      color: '66CCFF',
      readerNote: '跨页的个人想法',
    },
    headers,
  );
  await tab('AI 会话');
  const input = page.getByTestId('ai-chat-input');
  await input.fill('旧会话问题');
  await page.getByTestId('ai-chat-send-btn').click();
  await page.locator('[data-chat-answer]').getByText('合成答复第1次', { exact: true }).waitFor();
  await page.getByTestId('ai-chat-send-btn').waitFor();
  await wait(async () => (await read('ai/sessions')).sessions[0]?.messages.length === 2);
  await page.goto(url + 'read/' + encodeURIComponent(key));
  const jump = page.getByLabel('跳转页码');
  await page.locator('[data-pdf-page] canvas').first().waitFor();
  await jump.fill('2');
  await jump.press('Enter');
  const span = page.locator('[data-pdf-offset]').filter({ hasText: '海上明月海上明月' });
  await span.evaluate((el) => {
    const range = document.createRange();
    range.setStart(el.firstChild, 4);
    range.setEnd(el.firstChild, 8);
    getSelection().removeAllRanges();
    getSelection().addRange(range);
    el.dispatchEvent(new MouseEvent('mouseup', { bubbles: true }));
  });
  await button('更多').click();
  await button('暂存为出处').click();
  const staged = await page.evaluate(async () =>
    (await import('/src/reader/noteReference.ts')).stagedPassages(),
  );
  assert.equal(staged[0].bookKey, key);
  assert.equal(staged[0].cfi, 'pdf-sel:v1:p=2&s=4&e=8');
  assert.equal(staged[0].content, '海上明月');
  // A second book may use the same PDF coordinates.
  await page.evaluate(async () => {
    const { stagePassage, stagedPassages } = await import('/src/reader/noteReference.ts');
    stagePassage({ ...stagedPassages()[0], bookKey: 'other', bookTitle: '另一本书', content: '不同的选文' });
  });
  await page.getByTitle('书内 AI 对话', { exact: true }).click();
  if (!await button('添加引用').isVisible()) await page.locator('.anx-chat-add > summary').click();
  await button('添加引用').click();
  const picker = page.getByRole('dialog', { name: '添加引用' });
  const choose = (text) => picker.locator('label').filter({ hasText: text }).locator('input').check();
  await picker.locator('label').filter({ hasText: '不同的选文' }).waitFor();
  await picker.getByPlaceholder('查找书名、章节或内容').fill('海上明月');
  await choose('海上明月');
  await button('查看内容').click();
  await page.getByRole('dialog', { name: '引用预览' }).getByText('海上明月').waitFor();
  await button('关闭引用预览').click();
  await picker.getByPlaceholder('查找书名、章节或内容').fill('');
  await button('原文标注').click();
  await choose('中文检索');
  await button('我的想法').click();
  await choose('跨页的个人想法');
  await button('会话').click();
  await choose('旧会话问题');
  await picker.getByLabel(/固定在本会话/).check();
  await snap('picker');
  await button('确认 · 4').click();
  if (!await button('添加引用').isVisible()) await page.locator('.anx-chat-add > summary').click();
  await button('添加引用').click();
  await choose('不同的选文');
  assert.equal(await picker.getByLabel(/固定在本会话/).isChecked(), false);
  await picker.locator('label').filter({ hasText: '不同的选文' }).locator('input').uncheck();
  assert.equal(await picker.getByLabel(/固定在本会话/).isChecked(), true);
  await button('确认 · 4').click();
  assert.equal(hits.length, 1);
  await page.getByTestId('inbook-ai-send-btn').click();
  await page.locator('[data-chat-answer]').getByText('合成答复第2次', { exact: true }).waitFor();
  await wait(async () => (await button('取消固定').count()) === 4);
  const bookSession = async () => (await read('ai/sessions')).sessions.find((s) => s.bookKey === key);
  const saved = await bookSession();
  const full = saved.messages[0].content;
  for (const piece of [
    '海上明月',
    '中文检索',
    '跨页的个人想法',
    '旧会话问题',
    '合成答复第1次',
    '请结合引用的内容谈谈你的看法。',
  ])
    assert(full.includes(piece), piece);
  assert.equal(full.split('> 【').length, 5);
  assert(!full.includes('不同的选文'));
  // The model gets the current book and page after the exact saved question.
  // This transient context must not enter the transcript or unbound turns.
  const currentTurn = (index) => {
    const [content, context, ...rest] = hits[index].messages.at(-1).content.split('\n\n【当前书籍】');
    assert.equal(rest.length, 0);
    assert.match(context, /^《sample》（作者：，当前进度：\d+%）/);
    return { content, context };
  };
  assert.equal(currentTurn(1).content, full);
  assert.match(currentTurn(1).context, /【当前章节正文（第 2 页）】\n海上明月海上明月\n中文检索第三节$/);
  assert(!full.includes('【当前章节正文'));
  assert(!full.includes('【当前书籍】'));
  await snap('inbook');
  console.log(
    'PASS PDF selection offset 4..8, preview, manual multi-select across four tabs and references-only turn',
  );
  await page.goto(url + 'ai?session=' + saved.id);
  if (saved.scope === 'current_chapter') {
    await page.getByText('「本章」需要书内的阅读位置。', { exact: false }).waitFor();
    await page.locator('summary[aria-label="对话参数"]').click();
    await page.getByTestId('ai-scope-select').selectOption('general');
    await page.locator('summary[aria-label="对话参数"]').click();
  }
  await wait(async () => (await button('取消固定').count()) === 4);
  await page
    .locator('[data-chat-answer] p')
    .last()
    .evaluate((el) => {
      const range = document.createRange();
      range.setStart(el.firstChild, 0);
      range.setEnd(el.firstChild, 4);
      getSelection().removeAllRanges();
      getSelection().addRange(range);
    });
  await button('引用选中文字').click();
  await button('移除引用').click();
  if (!await button('添加引用').isVisible()) await page.locator('.anx-chat-add > summary').click();
  await button('添加引用').click();
  await button('会话').click();
  await picker.getByText('已固定到本会话').first().waitFor();
  await button('关闭添加引用').click();
  await input.fill('下一轮');
  const send = page.getByTestId('ai-chat-send-btn');
  await send.click();
  await page.locator('[data-chat-answer]').getByText('合成答复第3次', { exact: true }).waitFor();
  assert.equal(currentTurn(2).content, '下一轮');
  assert(!currentTurn(2).context.includes('【当前章节正文'));
  await page.locator('summary[aria-label="会话菜单"]').click();
  await button('压缩上下文').click();
  await button('立即压缩').click();
  await page.getByText('已压缩当前分支的早期对话，历史原文已保留。').waitFor();
  await wait(async () => !!(await bookSession()).contextSummary);
  await page.reload();
  await wait(async () => (await button('取消固定').count()) === 4);
  await input.fill('摘要后追问');
  await send.click();
  await page.locator('[data-chat-answer]').getByText('合成答复第5次', { exact: true }).waitFor();
  await snap('compressed');
  const prompt = currentTurn(4).content;
  assert(prompt.includes('跨页的个人想法') && prompt.endsWith('摘要后追问'));
  const native = (await read('sync/ai-history')).conversations.find((s) => s.id === saved.id);
  assert.equal(native.messages[0].content.content, full);
  assert.equal(native.messages[4].content.content, '摘要后追问');
  assert(!JSON.stringify(native).includes('localChatPins'));
  const stored = await page.evaluate(async () => {
    const { requestJson, currentDeviceId } = await import('/src/api/client.ts');
    const { readingTab } = await import('/src/api/readingOutbox.ts');
    const { entries } = await requestJson('/api/web/state', {
      headers: { 'X-Anx-Device': currentDeviceId(), 'X-Anx-Tab': readingTab },
    });
    return Object.entries(entries).filter(([k]) => k.startsWith('localChatPins.')).map(([, v]) => JSON.parse(v));
  });
  assert.equal(await page.evaluate(() => Object.keys(localStorage).some((k) => k.includes('localChatPins.'))), false);
  assert.equal(stored.length, 1);
  assert.equal(stored[0].length, 4);
  assert(stored[0].every((id) => /^[0-9a-f]{64}$/.test(id)));
  console.log(
    'PASS global AI reopens book chat, selected answer excerpt, reload, compacted prompt, original native transcript, cloud fingerprints only',
  );
  for (let i = 0; i < 4; i++) await button('取消固定').first().click();
  await input.fill('取消固定以后');
  await send.click();
  await page.locator('[data-chat-answer]').getByText('合成答复第6次', { exact: true }).waitFor();
  assert(!JSON.stringify(hits[5].messages).includes('跨页的个人想法'));
  await page.getByTestId('ai-chat-send-btn').waitFor();
  assert.equal((await bookSession()).messages[0].content, full);
  assert.deepEqual(errors, []);
  console.log('PASS unpin stops reinjection, original transcript unchanged, no external traffic');
} catch (e) {
  if (page) {
    console.error((await page.locator('body').innerText()).slice(0, 600));
    await page.screenshot({ path: output + '/error.png' }).catch(() => {});
  }
  throw e;
} finally {
  await browser?.close();
  if (server?.exitCode === null) {
    process.kill(-server.pid, 'SIGTERM');
    const exited = once(server, 'exit');
    await Promise.race([exited, delay(3000)]);
    if (server.exitCode === null && server.signalCode === null) {
      process.kill(-server.pid, 'SIGKILL');
      await exited;
    }
  }
  upstream?.closeAllConnections();
  upstream?.close();
  await vite?.close();
  await fs.rm(dir, { recursive: true, force: true });
}

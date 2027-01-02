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
const dir = await fs.mkdtemp(path.join(work, 'anx-message-details-'));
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
    if (req.url().includes('/api/ai/chat/stream')) {
      if (process.env.DETAIL) console.error('stream failed in', new URL(page.url()).pathname, req.failure().errorText);
      errors.push(req.failure().errorText);
    }
  });
  page.on('pageerror', (e) => {
    errors.push(e.message);
    console.error(e.message);
  });
  page.setDefaultTimeout(35000);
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

  const hits = [];
  let release;
  const gate = new Promise((resolve) => (release = resolve));
  upstream = http.createServer(async (req, res) => {
    const chunks = [];
    for await (const chunk of req) chunks.push(chunk);
    const data = JSON.parse(Buffer.concat(chunks).toString());
    hits.push(data);
    const message =
      hits.length === 1
        ? {
            role: 'assistant',
            content: null,
            tool_calls: [
              {
                id: 'call-calc',
                type: 'function',
                function: { name: 'calculator', arguments: JSON.stringify({ expression: '752+159' }) },
              },
              { id: 'call-time', type: 'function', function: { name: 'current_time', arguments: '{}' } },
            ],
          }
        : {
            role: 'assistant',
            content:
              hits.length === 2
                ? "<think>PRIVATE</think>工具后的公开回答<tool-step name='search_notes' status='success'/>"
                : JSON.stringify(data.messages).includes('@AI')
                  ? "<think>PRIVATE</think>公开楼层<tool-step name='calculator' status='success'/>"
                  : '普通追问的回答',
          };
    if (hits.length === 2) await gate;
    res.setHeader('content-type', 'application/json; charset=utf-8');
    res.end(
      JSON.stringify({
        choices: [{ message }],
        usage: { prompt_tokens: 4, completion_tokens: 3, prompt_tokens_details: { cached_tokens: 2 } },
      }),
    );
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

  const pathNotes = 'books/' + encodeURIComponent(key) + '/notes';
  const cfi = 'pdf-sel:v1:p=2&s=4&e=8';
  const notes = async () => (await read(pathNotes)).notes;
  await api(
    'POST',
    pathNotes,
    {
      type: 'highlight',
      cfi,
      content: '海上明月',
      readerNote: '我的旧笔记',
      chapter: '第 2 页',
      color: '66CCFF',
    },
    headers,
  );
  await page.goto(url + 'read/' + encodeURIComponent(key));
  const jump = page.getByLabel('跳转页码');
  await page.locator('[data-pdf-page] canvas').first().waitFor();
  await jump.fill('2');
  await jump.press('Enter');
  // A real drag would move focus out of the input before creating the range.
  await jump.blur();
  const span = page.locator('[data-pdf-offset]').filter({ hasText: '海上明月海上明月' });
  await page.locator('.anx-pdf-mark').first().waitFor();
  await span.evaluate((el) => {
    const range = document.createRange();
    range.setStart(el.firstChild, 4);
    range.setEnd(el.firstChild, 8);
    getSelection().removeAllRanges();
    getSelection().addRange(range);
    if (getSelection().toString().trim() !== '海上明月')
      throw Error('unexpected PDF selection: ' + getSelection().toString());
    el.dispatchEvent(new MouseEvent('mouseup', { bubbles: true }));
  });

  await button('问 AI').click();
  const input = page.getByTestId('inbook-ai-input');
  await page.locator('summary[aria-label^="工具"]').first().click();
  await page.getByText('时间与计算器', { exact: true }).click();
  await page.getByLabel('计算器').check();
  await page.getByLabel('当前时间').check();
  await page.locator('summary').filter({ hasText: '工具 · 2' }).click();
  await input.fill('计算并查询当前时间');
  // The saved answer can arrive via the session feed before the browser
  // closes its SSE response. Finish each POST before leaving the page.
  const streamFinished = () => page.waitForResponse(response =>
    new URL(response.url()).pathname === '/api/ai/chat/stream' && response.request().method() === 'POST'
  ).then(response => response.finished());
  const inBookStream = streamFinished();
  await page.getByTestId('inbook-ai-send-btn').click();
  await wait(() => hits.length === 2, 30000);
  const tools = page.locator('details[aria-label="工具过程"]');
  await tools.locator('.anx-step > summary').filter({ hasText: '计算器' }).click();
  assert.match(await tools.innerText(), /752\+159 = 911/);
  assert.match(await tools.innerText(), /当前时间 · 已完成/);
  await snap('inbook-live');
  release();
  const answer = page.locator('[data-chat-answer]').getByText('工具后的公开回答', { exact: true });
  await answer.waitFor();
  assert.equal(await inBookStream, null);
  const actions = page.locator('summary[aria-label=回答操作]').last();
  const openActions = async () => {
    if (!await actions.evaluate((summary) => summary.parentElement.open)) await actions.press('Enter');
  };
  await openActions();
  await button('存为笔记').click();
  const dialog = page.getByRole('dialog', { name: '存为读书笔记' });
  const check = dialog.getByLabel('追加到本轮选文的原标注');
  const body = dialog.getByLabel('笔记正文');
  await check.check();
  assert.equal(await body.inputValue(), '工具后的公开回答');
  await body.fill('编辑过的回答');
  await snap('append');
  await button('确认追加').click();
  await wait(async () => (await notes())[0].readerNote === '我的旧笔记\n\n---\n编辑过的回答');
  assert.equal((await notes()).length, 1);
  console.log(
    'PASS two real local tools, live receipts, edited answer appended once to exact quoted highlight',
  );
  await openActions();
  await button('存为笔记').click();
  await check.check();
  const n = (await notes())[0];
  await api(
    'PUT',
    'notes/' + encodeURIComponent(n.noteKey),
    { bookKey: key, readerNote: '别处更新' },
    { ...headers, 'x-anx-base-seq': String(n.serverSeq) },
  );
  // A push update may disable the button between a Playwright actionability
  // check and the click. Both refusal paths leave the editor intact.
  await button('确认追加').evaluate((b) => b.click());
  await dialog.getByRole('alert').waitFor();
  assert.equal((await notes())[0].readerNote, '别处更新');
  assert.equal(await body.inputValue(), '工具后的公开回答');
  await dialog.getByRole('button', { name: '取消', exact: true }).click();
  const session = async () => (await read('ai/sessions')).sessions.find((s) => s.bookKey === key);
  const saved = await session();
  assert.equal(saved.messages[1].toolSteps.length, 2);
  assert.equal(saved.messages[1].content, '工具后的公开回答');
  console.log('PASS concurrent edit preserved with local input retained');
  await page.goto(url + 'ai?session=' + saved.id);
  if (saved.scope === 'current_chapter') {
    await page.getByText('「本章」需要书内的阅读位置。', { exact: false }).waitFor();
    await page.locator('summary[aria-label="对话参数"]').click();
    await page.getByTestId('ai-scope-select').selectOption('general');
    await page.locator('summary[aria-label="对话参数"]').click();
  }
  await answer.waitFor();
  await tools.locator('.anx-step > summary').filter({ hasText: '计算器' }).click();
  assert.match(await tools.innerText(), /752\+159 = 911/);
  assert.equal(hits.length, 2);
  await button('整条回答用量').click();
  const usage = page.getByRole('group', { name: '整条回答的用量' });
  assert.deepEqual(await usage.locator('div').allTextContents(), [
    'input_tokens:8', 'output_tokens:6', 'total_tokens:14', 'cached_tokens:4', 'reasoning_tokens:—',
  ]);
  console.log('PASS five aggregate usage fields over both tool requests, including missing reasoning');
  await snap('global-history');
  await page.keyboard.press('Escape');
  await usage.waitFor({ state: 'hidden' });
  await openActions();
  await button('存为笔记').click();
  assert.equal(await dialog.getByLabel('摘录').inputValue(), '海上明月');
  await dialog.getByLabel('摘录').fill('独立摘录');
  await dialog.getByLabel('暖阳黄').click();
  await dialog.getByRole('button', { name: '保存', exact: true }).click();
  await wait(async () => (await notes()).length === 2);
  const independent = (await notes()).find((n) => /^ai-note:\d+$/.test(n.cfi));
  assert.equal(independent.content, '独立摘录');
  assert.equal(independent.readerNote, '工具后的公开回答');
  assert.equal(independent.color.toUpperCase(), 'FFEB3B');
  assert.equal(independent.type, 'highlight');
  await page.getByTestId('ai-chat-input').fill('普通追问');
  const globalStream = streamFinished();
  await page.getByTestId('ai-chat-send-btn').click();
  await page.locator('[data-chat-answer]').getByText('普通追问的回答', { exact: true }).waitFor();
  assert.equal(await globalStream, null);
  const prompt = JSON.stringify(hits[2].messages);
  assert.doesNotMatch(prompt, /752\+159|call-calc|tool_steps|toolSteps|PRIVATE|tool-step/);
  assert.match(prompt, /工具后的公开回答/);
  assert.equal(hits.length, 3);
  assert.equal((await session()).messages[1].toolSteps.length, 2);
  console.log('PASS global reload shows history, no replay, standalone note, followup omits tool data');
  const searchChat = async (term) =>
    (await read('search?scope=all&q=' + encodeURIComponent(term))).hits.filter(
      (h) => h.entityType === 'ai_session',
    );
  await wait(async () => (await searchChat('公开回答')).length === 1);
  for (const term of ['752', '911', 'PRIVATE', 'calculator'])
    assert.equal((await searchChat(term)).length, 0);
  console.log('PASS full-text search finds public answer only; no receipt or private reasoning match');
  const operationId = crypto.randomUUID().replaceAll('-', '');
  const text = '@AI 回复这个想法';
  await api(
    'POST',
    pathNotes,
    { type: 'thought', cfi, content: '海上明月', readerNote: text, chapter: '第 2 页', color: '66CCFF' },
    { ...headers, 'x-anx-operation': operationId },
  );
  const response = await fetch(address + '/api/ai/chat/stream', {
    method: 'POST',
    headers: { ...headers, 'Content-Type': 'application/json' },
    body: JSON.stringify({
      bookKey: key,
      scope: 'thought',
      thought: { operationId, cfi },
      messages: [{ role: 'user', content: text }],
    }),
  });
  const raw = await response.text();
  assert.match(raw, /公开楼层/);
  assert.match(raw, /event: delta\ndata: .*公开楼层/);
  assert.doesNotMatch(raw, /PRIVATE|tool-step|toolSteps|event: citations/);
  assert.equal((await notes()).find((n) => n.isAiThought)?.readerNote, '公开楼层');
  assert.deepEqual(errors, []);
  console.log('PASS only public answer in @AI event and thought; no external traffic');
  const beforeSettings = hits.length;
  const settings = url + 'settings?section=ai&item=display';
  const switches = [
    ['默认折叠代码块', true], ['代码语法高亮', false], ['长行自动换行', false],
    ['折叠中间步骤', true], ['始终展开详细信息', true], ['在用户消息中渲染 Markdown', false],
    ['在回答消息中渲染 Markdown', false], ['在文件和引用预览中渲染 Markdown', false],
  ];
  await page.goto(settings);
  for (const [name, next] of switches) {
    const field = page.getByRole('switch', { name });
    assert.equal(await field.isChecked(), !next);
    await field.click();
  }
  await page.getByRole('slider', { name: '会话字号' }).press('End');
  await page.evaluate(async () => (await import('/src/api/cloudState.ts')).cloudState.flush());
  // A fresh incognito context cannot see this tab's storage or JavaScript.
  const second = await browser.newPage({ viewport: { width: 1040, height: 900 } });
  try {
    second.on('request', request => {
      const current = new URL(request.url());
      if (current.protocol.startsWith('http') && current.origin !== new URL(url).origin) errors.push('external request');
    });
    second.on('pageerror', e => errors.push(e.message));
    await second.goto(url);
    await second.locator('input[type=password]').fill(password);
    await second.locator('form button[type=submit]').click();
    await second.getByRole('navigation', { name: '主导航' }).waitFor();
    await second.goto(settings);
    for (const [name, next] of switches) assert.equal(await second.getByRole('switch', { name }).isChecked(), next);
    assert.equal(await second.getByRole('slider', { name: '会话字号' }).inputValue(), '24');
    assert(await second.getByRole('switch', { name: '代码语法高亮' }).isDisabled());
  } finally {
    await second.close();
  }
  assert.equal(hits.length, beforeSettings);
  assert.deepEqual(errors, []);
  console.log('PASS all eight display preferences and 24px text survived sign-in from an independent browser context');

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

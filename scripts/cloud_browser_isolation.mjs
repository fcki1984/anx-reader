// Run at repository root after installing web and server dependencies.
// CHROME=/path/to/chromium [EVIDENCE=/existing/dir] node scripts/cloud_browser_isolation.mjs
// Two temporary libraries behind the same local origin, one fresh browser
// profile. No real accounts, existing data directories or upstream requests.
import assert from 'node:assert/strict';
import { mkdtemp, rm } from 'node:fs/promises';
import { spawn } from 'node:child_process';
import fs from 'node:fs';
import { once } from 'node:events';
import http from 'node:http';
import path from 'node:path';
import { tmpdir } from 'node:os';
import { setTimeout as delay } from 'node:timers/promises';
const root = process.cwd();
const web = path.join(root, 'web_client');
const { createServer } = await import(path.join(web, 'node_modules/vite/dist/node/index.js'));
const dir = await mkdtemp(path.join(tmpdir(), 'anx-tab-isolation-'));
const handoffPort = Number(process.env.ANX_SYNTHETIC_PORT || 0);
const pw = handoffPort ? process.env.ANX_SYNTHETIC_PW : crypto.randomUUID();
const network = {};
const unexpectedRequests = [];
const proxyRequests = new Set();
const running = [];
let vite;
const local = '127.0.0.1';
async function port() {
  const s = http.createServer();
  s.listen(0, local);
  await once(s, 'listening');
  const p = s.address().port;
  s.close();
  await once(s, 'close');
  return p;
}
async function waitFor(f, ms = 20000) {
  const end = Date.now() + ms;
  let last;
  while (Date.now() < end) {
    try {
      const val = await f();
      if (val) return val;
    } catch (e) {
      last = e;
    }
    await delay(120);
  }
  throw last || Error('timed out ' + String(f).slice(0, 120));
}
function start(exe, args, cwd) {
  const p = spawn(exe, args, { cwd, detached: true, stdio: 'ignore' });
  running.push(p);
  return p;
}
async function server(label) {
  const args = ['bin/server.dart', '--data-dir', path.join(dir, label)];
  const srv = path.join(root, 'server');
  const init = start('dart', [...args, 'init-auth', '--password', pw], srv);
  assert.equal((await once(init, 'exit'))[0], 0);
  const p = await port();
  start('dart', [...args, 'serve', '--host', local, '--port', String(p)], srv);
  await waitFor(async () => (await fetch('http://' + local + ':' + p + '/api/health')).ok, 120000);
  return p;
}
async function tab(cdp, url) {
  const target = await (await fetch(cdp + '/json/new?about:blank', { method: 'PUT' })).json();
  const ws = new WebSocket(target.webSocketDebuggerUrl);
  await once(ws, 'open');
  let id = 0;
  const awaiting = new Map();
  const events = [];
  const loadErrors = [];
  const dialogs = [];
  let acceptNext = false;
  let picker;
  ws.onmessage = ({ data }) => {
    const message = JSON.parse(data);
    if (message.id) {
      awaiting.get(message.id)?.(message);
      awaiting.delete(message.id);
    }
    if (message.method === 'Network.eventSourceMessageReceived') events.push(message.params.eventName);
    if (message.method === 'Runtime.exceptionThrown') {
      const { exception, lineNumber, columnNumber } = message.params.exceptionDetails;
      loadErrors.push([exception?.className ?? 'exception', lineNumber, columnNumber]);
    }
    if (message.method === 'Network.responseReceived') {
      const { type, response } = message.params;
      if (['Script', 'Document', 'Stylesheet'].includes(type) && response.status >= 400) {
        loadErrors.push([type, response.status, new URL(response.url).pathname]);
      }
    }
    if (message.method === 'Network.requestWillBeSent') {
      const uri = new URL(message.params.request.url);
      if (['http:', 'https:'].includes(uri.protocol) && uri.origin !== new URL(url).origin)
        unexpectedRequests.push(uri.origin);
    }
    if (message.method === 'Page.fileChooserOpened') picker = message.params;
    if (message.method === 'Page.javascriptDialogOpening') {
      dialogs.push(message.params);
      void send('Page.handleJavaScriptDialog', { accept: acceptNext });
      acceptNext = false;
    }
  };
  const send = (method, params = {}) =>
    new Promise((resolve, reject) => {
      awaiting.set(++id, (msg) => (msg.error ? reject(Error(msg.error.message)) : resolve(msg.result)));
      ws.send(JSON.stringify({ id, method, params }));
    });
  await send('Network.enable');
  await send('Page.enable');
  await send('Runtime.enable');
  await send('Emulation.setDeviceMetricsOverride', {
    width: 390,
    height: 844,
    deviceScaleFactor: 1,
    mobile: true,
  });
  const started = Date.now();
  const navigation = await send('Page.navigate', { url });
  if (navigation.errorText) throw Error(navigation.errorText);
  const run = async (expression, userGesture = false) => {
    const r = await send('Runtime.evaluate', {
      expression,
      userGesture,
      returnByValue: true,
      awaitPromise: true,
    });
    if (r.exceptionDetails) throw Error(r.exceptionDetails.exception?.description ?? r.exceptionDetails.text);
    return r.result.value;
  };
  // This fixture starts with an empty Vite cache. Keep dependency transforms
  // separate from the response time allowed for each interaction and login.
  try {
    await waitFor(async () => loadErrors.length ||
      run("!!document.querySelector('#root')?.firstElementChild"), 120_000);
    assert.deepEqual(loadErrors, [], 'initial page failed to load');
    console.log('Cold development page mounted in', Date.now() - started, 'ms');
  } catch (error) {
    const state = await run(`[document.readyState, performance.getEntriesByType('resource').length]`)
      .catch(() => null);
    console.error('Initial page state', state, loadErrors.slice(-3));
    ws.close();
    throw error;
  }
  const fill = async (selector, text) => {
    const field = 'document.querySelector(' + JSON.stringify(selector) + ')';
    await waitFor(() => run(`!!${field}?.matches(':enabled') && !!${field}.getClientRects().length`));
    await run(`${field}.focus(); ${field}.select()`);
    await send('Input.insertText', { text });
    assert(await run(`${field}.value === ${JSON.stringify(text)}`), 'input was not updated: ' + selector);
  };
  const button = async (label, scope = 'body') => {
    const match = `[...document.querySelectorAll(${JSON.stringify(scope + ' button:enabled')})].find(
      el => el.innerText.trim() === ${JSON.stringify(label)} && el.getClientRects().length)`;
    await waitFor(() => run(`!!(${match})`));
    await run(`(${match}).click()`, true);
  };
  const chooseBooks = async (files) => {
    await send('Page.setInterceptFileChooserDialog', { enabled: true });
    await button('导入', 'header');
    const chosen = await waitFor(() => picker);
    assert.equal(chosen.mode, 'selectMultiple');
    await send('DOM.setFileInputFiles', { backendNodeId: chosen.backendNodeId, files });
    await send('Page.setInterceptFileChooserDialog', { enabled: false });
  };
  const confirm = async (accept, expected, action) => {
    const count = dialogs.length;
    acceptNext = accept;
    await action();
    assert.equal(dialogs.length, count + 1);
    assert.equal(dialogs.at(-1).type, 'confirm');
    assert.match(dialogs.at(-1).message, expected);
  };
  return {
    send,
    run,
    events,
    fill,
    button,
    chooseBooks,
    confirm,
    text: () => run('document.body?.innerText'),
    close: () => ws.close(),
  };
}
let a, b;
try {
  const [A, B] = handoffPort ? [handoffPort] : await Promise.all([server('a'), server('b')]);
  let upstream = A;
  vite = await createServer({
    root: web,
    configFile: path.join(web, 'vite.config.ts'),
    cacheDir: path.join(dir, 'vite-cache'),
    server: { host: local, port: await port(), strictPort: true, hmr: false, watch: null },
    logLevel: 'error',
    plugins: [
      {
        name: 'synthetic-switch',
        enforce: 'pre',
        configureServer(s) {
          s.middlewares.use((req, res, next) => {
            if (!req.url.startsWith('/api/')) return next();
            // Fixture preparation uses only PUT for services and sessions.
            // No model, auxiliary agent or service test may run in isolation mode.
            if (!handoffPort && req.method === 'POST' && /^\/api\/(ai|services)\//.test(req.url)) {
              unexpectedRequests.push(req.url.split('?')[0]);
              res.writeHead(403);
              res.end();
              return;
            }
            if (network.hold && req.method !== 'GET') {
              res.writeHead(503);
              res.end();
              return;
            }
            const request = http.request(
              { host: local, port: upstream, path: req.url, headers: req.headers, method: req.method },
              (r) => {
                if (
                  network.lose &&
                  req.url.endsWith('/notes') &&
                  req.method === 'POST' &&
                  r.statusCode === 201
                ) {
                  network.lost = true;
                  network.lose = false;
                  r.resume();
                  res.writeHead(502);
                  res.end();
                  return;
                }
                res.writeHead(r.statusCode, r.headers);
                r.pipe(res);
                res.on('close', () => r.destroy());
              },
            );
            // Reload may abort EventSource before the server sends headers.
            // Close that upstream as well, even with an externally owned server.
            proxyRequests.add(request);
            request.once('close', () => proxyRequests.delete(request));
            res.once('close', () => request.destroy());
            request.on('error', () => {
              if (res.destroyed || res.writableEnded) return;
              res.writeHead(502);
              res.end();
            });
            req.pipe(request);
          });
        },
      },
    ],
  });
  await vite.listen();
  const url = vite.resolvedUrls.local[0];
  const cp = await port();
  const cdp = 'http://' + local + ':' + cp;
  start(
    process.env.CHROME || 'chromium',
    [
      ...(process.getuid?.() === 0 ? ['--no-sandbox'] : []),
      '--disable-gpu',
      '--disable-dev-shm-usage',
      '--headless',
      '--disable-background-networking',
      '--host-resolver-rules=MAP * ~NOTFOUND, EXCLUDE 127.0.0.1',
      '--user-data-dir=' + path.join(dir, 'chrome'),
      '--remote-debugging-address=' + local,
      '--remote-debugging-port=' + cp,
      'about:blank',
    ],
    dir,
  );
  const version = await waitFor(async () => (await fetch(cdp + '/json/version')).json());
  console.log('Real tabs, 390x844', version.Browser);
  const login = async (t) => {
    await t.fill('input[type=password]', pw);
    await t.run("document.querySelector('form button[type=submit]:enabled').click()");
    await waitFor(() => t.events.includes('ready'));
    await waitFor(async () => (await t.text()).includes('书架'));
  };
  a = await tab(cdp, url);
  await login(a);
  const binding = await a.run(
    'fetch("/api/auth/me").then(r=>r.json()).then(({libraryId,generation})=>({libraryId,generation}))',
  );
  assert(binding.libraryId && binding.generation);
  console.log('PASS tab A logged in, bookshelf rendered and real SSE ready');
  async function screenshot(t, name) {
    await t.run('document.fonts.ready.then(()=>true)');
    assert(await t.run('document.documentElement.scrollWidth <= innerWidth'));
    const image = await t.send('Page.captureScreenshot', { format: 'png' });
    if (process.env.EVIDENCE)
      fs.writeFileSync(path.join(process.env.EVIDENCE, name + '.png'), Buffer.from(image.data, 'base64'));
  }
  if (handoffPort) {
    const { handoff } = await import('./cloud_browser_handoff.mjs');
    await handoff(a, waitFor, screenshot, network);
  } else {
    // Upload through the same file picker as a reader, then inspect the visible
    // chapter in Foliate, not just the metadata returned by the API.
    const story = '第一章 启程\n云库正文可见。\n第二章 归来\n另一段文字。';
    const files = [
      ['窄屏测试.txt', story],
      ['重名副本.txt', story],
      ['空白.txt', '  '],
      ['测试二.txt', 'Different contents'],
    ].map(([name, text]) => {
      const file = path.join(dir, name);
      fs.writeFileSync(file, text);
      return file;
    });
    await a.chooseBooks(files);
    await waitFor(async () => (await a.text()).includes('跳过重复 1 本'));
    assert((await a.text()).includes('已导入 2 本'));
    assert((await a.text()).includes('1 本未导入'));
    await waitFor(() =>
      a.run(
        `Array.from(document.querySelectorAll('button')).find(el=>el.textContent.includes('窄屏测试'))?.innerText`,
      ),
    );
    await a.run(
      `Array.from(document.querySelectorAll('button')).find(el=>el.textContent.includes('窄屏测试')).click()`,
    );
    await waitFor(() =>
      a.run(`Array.from(document.querySelector('iframe')?.contentWindow.reader?.view?.renderer?.getContents() || [])
    .some(c => c.doc.body.innerText.includes('云库正文可见'))`),
    );
    await screenshot(a, 'cloud-txt');
    console.log('PASS picker upload, duplicate, empty input, later file and visible TXT chapter');
    for (const width of [320, 390, 900]) {
      await a.send('Emulation.setDeviceMetricsOverride', {
        width,
        height: 844,
        deviceScaleFactor: 1,
        mobile: true,
      });
      await waitFor(() =>
        a.run(`innerWidth === ${width} && Array.from(document.querySelectorAll('header button')).every(el => {
      const r=el.getBoundingClientRect();
      return r.width >= 32 && r.left >= 0 && r.right <= innerWidth;
    })`),
      );
    }
    await a.send('Emulation.setDeviceMetricsOverride', {
      width: 390,
      height: 844,
      deviceScaleFactor: 1,
      mobile: true,
    });
    await a.run(`document.querySelector('[title="目录与书签"]').click()`);
    await waitFor(() => a.run(`document.querySelector('aside')?.innerText.includes('归来')`));
    assert(await a.run(`document.querySelector('iframe').getBoundingClientRect().width === innerWidth`));
    await a.run(
      `Array.from(document.querySelectorAll('aside button')).find(el=>el.textContent.includes('归来')).click()`,
    );
    await waitFor(() =>
      a.run(`!document.querySelector('aside') && document.querySelector('iframe').contentWindow.reader.view.renderer.getContents()
    .some(c => c.doc.body.innerText.includes('另一段文字'))`),
    );
    await a.run(`document.querySelector('[aria-label="返回书架"]').click()`);
    console.log('PASS narrow title and actions, open chapter without shrinking book, return to shelf');
    await waitFor(async () => (await a.text()).includes('书架管理'));
    const cardCount = () => a.run(`document.querySelectorAll('article[data-book]').length`);
    const removeBook = async (accept) => {
      await waitFor(async () => await cardCount() === 2);
      await a.run(`document.querySelector('article [aria-label$="的更多操作"]').click()`);
      await a.button('移至回收站', 'dialog[open]');
      await waitFor(() => a.run(`document.querySelector('dialog[open]')?.innerText.includes('30 天')`));
      await a.button(accept ? '确认移至回收站 1 本' : '取消', 'dialog[open]');
      await waitFor(() => a.run(`!document.querySelector('dialog[open]')`));
    };
    await removeBook(false);
    assert.equal(await cardCount(), 2);
    await removeBook(true);
    await waitFor(async () => await cardCount() === 1);
    await a.button('回收站', 'header');
    await waitFor(async () => (await a.text()).includes('剩余 30 天'));
    await screenshot(a, 'cloud-trash');
    await a.button('恢复', 'article');
    await a.button('确认恢复到书架 1 本', 'dialog[open]');
    await waitFor(async () => (await a.text()).includes('回收站为空'));
    await a.button('返回书架', 'header');
    await waitFor(async () => await cardCount() === 2);
    console.log('PASS cancel removal, move to cloud trash, 30 days visible, restore to shelf');
    // Populate one synthetic conversation without asking a model to generate it.
    const visit = async (route) => a.send('Page.navigate', { url: new URL(route, url).href });
    const sessionId = 'sample-conversation';
    // Configuration only. No chat, web search or memory request goes out.
    await a.run(
      "import('/src/api/client.ts').then(async({api})=>api.updateServicesConfig({ai:{activeProviderId:'demo',providers:[{id:'demo',name:'本地示例',protocol:'openai',model:'fixture',baseUrl:'http://127.0.0.1:1/v1'}]},search:{baseUrl:'https://search.invalid/search'}}))",
    );
    await a.run(
      "import('/src/api/client.ts').then(async({api})=>api.upsertAiSession('sample-conversation',{bookKey:(await api.listBooks()).books[0].bookKey,title:'回到文本',customTags:['精读'],messages:[{id:'q',role:'user',content:'怎样理解这一段？'},{id:'r',role:'assistant',content:'**先看叙述者的语气。** 试着把这一段和前文放在一起读。'}]}))",
    );
    const menu = async (label) => {
      const summary = `document.querySelector('.anx-chat-menu > summary[aria-label^="${label}"]')`;
      await waitFor(() => a.run(`!!${summary}?.getClientRects().length`));
      await a.run(`if (!${summary}.parentElement.open) ${summary}.click()`);
      await waitFor(() => a.run(`${summary}.parentElement.open && document.querySelectorAll('.anx-chat-menu[open]').length === 1`));
    };
    await visit('/ai?session=' + sessionId);
    await menu('会话菜单');
    await a.button('标题与标签', 'header');
    await a.fill('dialog [aria-label="对话标签"]', '精读，回看，精读');
    await a.button('保存', 'dialog[aria-label="标题与标签"]');
    await waitFor(() => a.run("!document.querySelector('dialog[aria-label=标题与标签]')"));
    await waitFor(() =>
      a.run(
        "import('/src/api/client.ts').then(async({api})=>(await api.listAiSessions()).sessions[0]?.customTags?.join(',')==='精读,回看')",
      ),
    );
    await menu('对话参数');
    await waitFor(async () => (await a.text()).includes('自动记忆'));
    await menu('工具');
    const enable = async (label) => {
      const box = `[...document.querySelectorAll('.anx-chat-menu[open] label')].find(l=>l.innerText.includes(${JSON.stringify(label)}))?.querySelector('input[type=checkbox]:enabled')`;
      await waitFor(() => a.run(`!!(${box})?.getClientRects().length`));
      assert.equal(await a.run(`(${box}).checked`), false);
      await a.run(`(${box}).click()`);
      await waitFor(() => a.run(`(${box}).checked`));
    };
    await enable('在这本书里查原文');
    const bookAgent = "document.querySelector('.anx-chat-menu select[aria-label=书内检索]')";
    await waitFor(() => a.run(`${bookAgent}?.querySelector('option[value=direct]')?.textContent.includes('直接查原文')`));
    assert.equal(await a.run(`${bookAgent}.value`), '');
    await a.run(`${bookAgent}.value='direct'; ${bookAgent}.dispatchEvent(new Event('change', {bubbles:true}))`);
    await waitFor(() => a.run(`${bookAgent}.value==='direct'`));
    if (
      await a.run(
        "import('/src/api/client.ts').then(async({api})=>!!(await api.getServicesConfig()).semanticModel)",
      )
    ) {
      await enable('同时用云库本机模型检索');
      assert(!(await a.text()).includes('直接查网页'));
      console.log('PASS optional local semantic toggle stays independent of web search');
    } else console.log('INFO no local semantic model configured, optional control absent');
    await menu('联网搜索');
    await enable('允许联网搜索');
    await waitFor(async () => (await a.text()).includes('https://search.invalid/search'));
    const agent = "document.querySelector('.anx-chat-menu select[aria-label=联网搜索子代理]')";
    assert.equal(await a.run(`${agent}.value`), '');
    assert(await a.run(`Array.from(${agent}.options).every(o => o.value !== 'direct' && !o.textContent.includes('直接查网页'))`));
    const allowWeb = "[...document.querySelectorAll('.anx-chat-menu label')].find(l=>l.innerText.includes('允许联网搜索')).querySelector('input')";
    await waitFor(async () => (await a.text()).includes('请先选择联网搜索子代理模型'));
    await a.fill('[data-testid=ai-chat-input]', '保持这条草稿');
    await a.run("document.querySelector('[data-testid=ai-chat-send-btn]').click()");
    await waitFor(async () => (await a.text()).includes('请先选择联网搜索子代理模型'));
    assert.equal(await a.run("document.querySelector('[data-testid=ai-chat-input]').value"), '保持这条草稿');
    assert.equal(await a.run("import('/src/api/client.ts').then(async({api})=>(await api.listAiSessions()).sessions[0].messages.length)"), 2);
    await menu('联网搜索');
    await a.run(`${agent}.scrollIntoView({block:'center'})`);
    await screenshot(a, 'cloud-conversation-controls');
    await a.run(`${allowWeb}.click()`);
    await a.run(`const pick=${agent}; pick.selectedIndex=1; pick.dispatchEvent(new Event('change', {bubbles:true}))`);
    await waitFor(() => a.run(`!!${agent}.value && !${allowWeb}.checked`));
    await enable('允许联网搜索');
    await waitFor(() => a.run("document.querySelector('summary[aria-label=联网搜索]').dataset.enabled === 'true'"));
    assert.equal(await a.run(`${bookAgent}.value`), 'direct');
    assert.deepEqual(unexpectedRequests, []);
    console.log('PASS missing web agent preserves the draft, model selection grants no access, book lookup stays independent');
    await a.run("document.querySelector('summary[aria-label=联网搜索]').click()");
    await waitFor(() => a.run("!document.querySelector('.anx-chat-menu[open]')"));
    assert(!(await a.text()).includes('请先选择联网搜索子代理模型'));
    await a.run("document.querySelector('header').scrollTop=0");
    await screenshot(a, 'cloud-conversation');
    assert(
      await a.run(
        "document.querySelector('header').scrollWidth<=document.querySelector('header').clientWidth",
      ),
    );
    console.log('PASS narrow conversation, tag edits, and separate per-chat controls');
    const settingsButton = async (label) => {
      const selector = JSON.stringify('.anx-settings button[aria-label="' + label + '"]');
      await waitFor(() => a.run(`!!document.querySelector(${selector})?.getClientRects().length`));
      await a.run(`document.querySelector(${selector}).click()`);
    };
    await a.run(`document.querySelector('nav a[href="/settings"]').click()`);
    await settingsButton('AI 设置');
    for (const [label, kind, item] of [
      ['管理伴读角色', 'roles', '伴读角色（系统提示词）'],
      ['技能管理', 'skills', '技能管理'],
      ['管理个人记忆', 'memories', '记忆库'],
    ]) {
      const panel = 'section[aria-label="' + label + '"]';
      const panelButton = (name) => a.button(name, panel);
      await settingsButton(item);
      await waitFor(() => a.run(`!!document.querySelector('${panel}')`));
      const get = () =>
        a.run(
          `import('/src/api/client.ts').then(async({api})=>(await api.listReadingData('${kind}')).items)`,
        );
      const memory = kind === 'memories';
      const body = panel + ' form textarea';
      if (memory) await panelButton('新增记忆');
      await a.fill(panel + ' form input', '旅行');
      await a.fill(body, '先看章节');
      await panelButton(memory ? '保存记忆' : '保存条目');
      await panelButton('编辑');
      const [saved] = await get();
      assert(saved.revision);
      assert.equal(saved.data.body ?? saved.data.text, '先看章节');
      if (memory) assert.deepEqual(saved.data.tags, ['旅行']);
      else assert.equal(saved.data.name, '旅行');
      assert.equal(await a.run(`document.querySelector('${body}').value`), '先看章节');
      await a.fill(body, '先看目录');
      await panelButton(memory ? '保存记忆' : '保存修改');
      await waitFor(async () => {
        const items = await get();
        return items.length === 1 && items[0].revision && items[0].revision !== saved.revision;
      });
      const [edited] = await get();
      assert.equal(edited.id, saved.id);
      assert.equal(edited.data.body ?? edited.data.text, '先看目录');
      if (memory) assert.deepEqual(edited.data.tags, ['旅行']);
      else assert.equal(edited.data.name, '旅行');
      await waitFor(() => a.run(`document.querySelector('${panel}').innerText.includes('先看目录')`));
      if (memory) {
        await waitFor(() => a.run(`!document.querySelector('${body}')`));
        await screenshot(a, 'cloud-personal-memory');
        const forget = () => a.button('忘记', panel + ' article');
        await a.confirm(false, /忘记下列记忆[\s\S]*先看目录/, forget);
        assert.equal((await get())[0].revision, edited.revision);
        await a.confirm(true, /忘记下列记忆[\s\S]*先看目录/, forget);
      } else {
        await waitFor(() =>
          a.run(
            `document.querySelector('${body}').value==='' && !!document.querySelector('${panel} [title=删除]:enabled')`,
          ),
        );
        const remove = () => a.run(`document.querySelector('${panel} [title=删除]:enabled').click()`);
        await a.confirm(false, /确认删除「旅行」/, remove);
        assert.equal((await get())[0].revision, edited.revision);
        await a.confirm(true, /确认删除「旅行」/, remove);
      }
      await waitFor(async () => (await get()).length === 0);
      await waitFor(() => a.run(`!document.querySelector('${panel}').innerText.includes('先看目录')`));
      await settingsButton('返回AI 设置');
      console.log('PASS', kind, 'create, revision-checked edit with same id, delete and fresh read');
    }
    assert.equal(
      await a.run(
        "import('/src/api/client.ts').then(async({api})=>(await api.listAiSessions()).sessions[0].id)",
      ),
      sessionId,
    );
    await a.run(`document.querySelector('nav a[href="/"]').click()`);
    await waitFor(async () => (await a.text()).includes('书架管理'));
    await waitFor(async () => (await a.text()).includes('窄屏测试'));
    console.log('PASS role, skill and memory create, edit in place and delete with revisions');
    upstream = B;
    b = await tab(cdp, url);
    await login(b);
    const other = await b.run('fetch("/api/auth/me").then(r=>r.json()).then(({libraryId})=>libraryId)');
    assert.notEqual(other, binding.libraryId);
    console.log('PASS tab B logged in with new cookie and different library on same origin, real SSE ready');
    const qs = new URLSearchParams(binding);
    for (const route of ['events', 'books/id/cover', 'books/id/file/id.epub', 'comics/id/page/0']) {
      assert.equal(await a.run(`fetch("/api/${route}?${qs}").then(r=>r.status)`), 409);
    }
    console.log('PASS old event subscription reconnect, cover, file and comic URLs received 409');
    await waitFor(async () => (await a.text()).includes('云书库已切换'));
    assert(!(await a.text()).includes('书架管理'));
    assert((await b.text()).includes('书架'));
    console.log('PASS old tab blocked, current tab still usable');
    await screenshot(a, 'switch');
    await a.button('打开当前书架');
    await waitFor(async () => (await a.text()).includes('书架管理'));
    await waitFor(async () => (await a.text()).includes('把书籍拖到这里'));
    for (const t of [a, b]) {
      const summary = await t.run(`import('/src/api/client.ts').then(async({api})=>({
        books:(await api.listBooks()).books.length,
        sessions:(await api.listAiSessions()).sessions.length
      }))`);
      assert.deepEqual(summary, { books: 0, sessions: 0 });
      assert(!(await t.text()).includes('窄屏测试'));
    }
    console.log('PASS explicit reload opens current library with no books or chat from A in either tab');
    assert.equal(
      await b.run(`(async()=>{
    const me=await fetch('/api/auth/me').then(r=>r.json());
    const res=await fetch('/api/services/config',{method:'PUT',body:'{}',headers:{
    'Content-Type':'application/json','X-Anx-Client':'web','X-Anx-Library':me.libraryId,'X-Anx-Generation':me.generation}});
    return res.status;
  })()`),
      200,
    );
    const key = path.join(dir, 'b', 'secrets', 'services.key');
    fs.renameSync(key, key + '.saved');
    await b.send('Page.navigate', { url: url + 'settings?section=ai&item=providers' });
    await waitFor(async () => (await b.text()).includes('服务配置无法解锁'));
    await screenshot(b, 'locked');
    fs.renameSync(key + '.saved', key);
    await b.button('重新检查', '[role=alert]');
    await waitFor(async () => !(await b.text()).includes('服务配置无法解锁'));
    console.log('PASS missing service key notice and live recovery via recheck');
    await b.send('Page.navigate', { url: url + 'settings?section=appearance' });
    await waitFor(() => b.run('!!document.querySelector("[data-testid=settings-sync-prefs-btn]:enabled")'));
    await b.run('document.querySelector("[data-testid=settings-sync-prefs-btn]").click()');
    await waitFor(async () => (await b.text()).includes('云端还没有网页外观设置'));
    console.log('PASS missing web preferences keep local appearance');
    await b.button('退出登录');
    await waitFor(() => b.run('!!document.querySelector("input[type=password]")'));
    await waitFor(() => a.run('!!document.querySelector("input[type=password]")'));
    console.log('PASS logout in B also closes the reopened library in A');
    assert.deepEqual(unexpectedRequests, []);
    console.log('PASS no external browser requests or model/service invocations');
  }
} catch (e) {
  for (const t of [a, b])
    if (t)
      console.error('UI state', String(await t.text().catch(() => null)).slice(0, 950), t.events.slice(-3));
  throw e;
} finally {
  a?.close();
  b?.close();
  for (const p of running)
    if (p.exitCode === null)
      try {
        process.kill(-p.pid, 'SIGTERM');
      } catch {}
  for (const request of proxyRequests) request.destroy();
  await vite?.close();
  await delay(400);
  for (const p of running)
    if (p.exitCode === null)
      try {
        process.kill(-p.pid, 'SIGKILL');
      } catch {}
  await rm(dir, { recursive: true, force: true, maxRetries: 3 });
}

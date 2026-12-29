// Temporary Vite only. No account, model, or existing service required.
import assert from 'node:assert/strict';
import { mkdtemp, rm } from 'node:fs/promises';
import { tmpdir } from 'node:os';
import { join, resolve } from 'node:path';
import { createServer } from '../web_client/node_modules/vite/dist/node/index.js';
import { epub } from './cloud_browser_epub_fixture.mjs';
const { chromium, webkit } = await import(process.env.PLAYWRIGHT || 'playwright-core');
const root = await mkdtemp(join(tmpdir(), 'anx-chat-drafts-'));
const errors = [],
  sent = [],
  streams = [];
let server, browser, page;
try {
  server = await createServer({
    root: resolve('web_client'),
    cacheDir: join(root, 'vite'),
    logLevel: 'error',
    server: { host: '127.0.0.1', port: 0, hmr: false, watch: null },
  });
  await server.listen();
  const url = 'http://127.0.0.1:' + server.httpServer.address().port;
  browser = process.env.WEBKIT
    ? await webkit.launch({ executablePath: process.env.WEBKIT })
    : await chromium.launch({ executablePath: process.env.CHROME, args: ['--disable-gpu', '--no-sandbox'] });
  const context = await browser.newContext({ viewport: { width: 390, height: 844 }, hasTouch: !!process.env.CHECK_CHAT_TOUCH });
  console.log(process.env.WEBKIT ? 'WebKit' : 'Chromium', browser.version());
  context.setDefaultTimeout(12500);
  context.on('page', (p) => p.on('pageerror', (err) => errors.push(err.message)));
  if (process.env.DETAIL) {
    context.on('requestfailed', (r) => console.log(r.resourceType(), r.failure()?.errorText, new URL(r.url()).pathname));
    context.on('response', (r) => {
      if (r.status() >= 400) console.log(r.status(), new URL(r.url()).pathname);
    });
  }
  await context.addInitScript(() => {
    window.EventSource = class extends EventTarget {
      constructor() {
        super();
        window.events = this;
      }
      close() {}
    };
  });
  let libraryId = 'demo',
    generation = '1';
  const books = ['a', 'b'].map((bookKey) => ({
    bookKey,
    title: '同名书',
    format: 'epub',
    fileSha256: bookKey,
    filePath: 'book.epub',
    hasFile: true,
    lastReadPosition: '',
    progressHlc: 'test',
    readingPercentage: 0,
    progressUpdateTimeIso: new Date(0).toISOString(),
  }));
  const sessions = ['a1', 'a2', 'b1'].map((id) => ({
    id,
    bookKey: id[0],
    revision: 1,
    title: '会话' + id,
    messages: [
      { role: 'user', id: 'u', content: '问题' + id },
      { role: 'assistant', id: 'a', content: '回答' + id },
    ],
  }));
  let release,
    reject = false;
  await context.route('**/*', async (route) => {
    const req = route.request(),
      u = new URL(req.url()),
      path = u.pathname;
    if (u.origin !== url) {
      errors.push('external: ' + u.origin);
      return route.abort();
    }
    if (!path.startsWith('/api/')) return route.continue();
    if (path === '/api/auth/me') return route.fulfill({ json: { deviceId: 'test', libraryId, generation } });
    if (path === '/api/services/config')
      return route.fulfill({
        json: {
          translate: { provider: 'ai', baseUrl: '', sourceLang: 'auto', targetLang: 'zh', defaultMode: 'off', stackedMobile: true },
          tts: { engine: 'browser', baseUrl: '', model: '', voice: '', speed: 1 },
          ...(process.env.CHECK_CHAT_UI && { search: { baseUrl: url + '/never-search' } }),
          ai: {
            activeProviderId: 'local',
            providers: [{
              id: 'local', name: '合成服务', model: 'picture', models: ['gpt-3.5-turbo'],
              protocol: 'openai', baseUrl: url + '/never-contacted',
            }],
          },
        },
      });
    if (path === '/api/ai/sessions')
      return route.fulfill({
        json: {
          sessions: sessions.filter(
            (s) => !u.searchParams.get('bookKey') || u.searchParams.get('bookKey') === s.bookKey,
          ),
        },
      });
    if (path.startsWith('/api/ai/sessions/') && req.method() === 'PUT') {
      const id = path.split('/').pop(),
        payload = req.postDataJSON();
      const original = sessions.find((s) => s.id === id);
      if (payload.activeTip !== undefined && original?.messages.length === payload.messages.length && payload.continueFrom === undefined) {
        assert(original.leaves.includes(payload.activeTip));
        original.activeTip = payload.activeTip;
        original.revision++;
        return route.fulfill({ json: { ok: true, session: original, seq: original.revision } });
      }
      sent.push({ id, payload });
      if (reject)
        return route.fulfill({ status: 409, json: { error: 'conversation_changed', message: '会话已变化' } });
      await new Promise((resolve) => {
        release = resolve;
      });
      const saved = { ...payload, id, revision: (payload.revision ?? 0) + 1 };
      const index = sessions.findIndex((s) => s.id === id);
      if (index < 0) sessions.push(saved);
      else sessions[index] = saved;
      return route.fulfill({ json: { ok: true, session: saved, seq: saved.revision } });
    }
    if (path === '/api/ai/chat/stream') {
      streams.push(req.postDataJSON());
      return route.fulfill({
        contentType: 'text/event-stream',
        body: 'event: done\ndata: {"text":"完成","citations":[]}\n\n',
      });
    }
    if (path.endsWith('.epub')) return route.fulfill({ contentType: 'application/epub+zip', body: epub });
    if (/^\/api\/books\/[ab]$/.test(path))
      return route.fulfill({ json: books.find((b) => b.bookKey === path.at(-1)) });
    if (path.endsWith('/progress'))
      return route.fulfill({ json: { ...req.postDataJSON(), progressHlc: 'test' } });
    return route.fulfill({
      json: {
        books,
        items: [],
        groups: [],
        tags: [],
        notes: [],
        values: {},
        payload: {},
        themes: [],
        conflicts: [],
      },
    });
  });
  const button = (name, p = page) => p.getByRole('button', { name, exact: true });
  const input = (p = page) => p.getByTestId('ai-chat-input');
  const inside = () => page.getByTestId('inbook-ai-input');
  const choose = async (id, p = page) => {
    await button('会话列表', p).click();
    await p.getByText('会话' + id, { exact: true }).click();
    await p.waitForURL('**/ai?session=' + id);
    await p.getByText('回答' + id, { exact: true }).waitFor();
  };
  const visibleReview = async () => {
    const action = button('沿当前显示的分支继续');
    await action.waitFor();
    assert(await action.evaluate((el) => {
      const r = el.getBoundingClientRect();
      return el.contains(document.elementFromPoint(r.left + r.width / 2, r.top + r.height / 2));
    }), 'review action should be reachable before scrolling the tools');
  };
  const notifySession = () => page.evaluate(() =>
    window.events.dispatchEvent(
      new MessageEvent('sync', {
        data: JSON.stringify({ changes: [{ type: 'ai.session' }], sourceDevice: 'other' }),
      }),
    ),
  );
  const phoneTurn = async (id, reply) => {
    const session = sessions.find((s) => s.id === id);
    const qid = 'phone-q-' + ++session.revision;
    session.messages.push({ role: 'user', id: qid, content: '来自手机的追问' });
    await notifySession();
    await page.locator(`[data-chat-row="${qid}"]`).waitFor();
    const revision = ++session.revision;
    session.messages.push({ role: 'assistant', id: 'phone-a-' + revision, content: reply });
    await notifySession();
    await page.getByText(reply, { exact: true }).waitFor();
    return { revision, tip: session.messages.length - 1 };
  };
  const blank = async () => {
    await button('会话列表').click();
    await page.getByTestId('ai-new-session-btn').click();
    await page.waitForURL('**/ai');
  };
  const expectText = async (locator, text) => {
    await locator.evaluate(
      (el, text) =>
        new Promise((resolve, reject) => {
          const start = Date.now();
          const tick = () => {
            if (!el.disabled && el.value === text) resolve();
            else if (Date.now() - start > 4000) reject(Error(JSON.stringify([el.disabled, el.value, text])));
            else requestAnimationFrame(tick);
          };
          tick();
        }),
      text,
    );
  };
  const snap = async (name) => {
    assert(await page.evaluate(() => document.documentElement.scrollWidth <= innerWidth));
    if (process.env.EVIDENCE)
      await page.screenshot({
        path: join(process.env.EVIDENCE, browser.version().split('.')[0] + '-chat-' + name + '.png'),
      });
  };
  page = await context.newPage();
  if (process.env.CHECK_CHAT_UI) {
    const { checkChatUi } = await import('./cloud_browser_chat_ui.mjs');
    await checkChatUi({ page, sessions, button, snap, url, blank, expectText, touch: !!process.env.CHECK_CHAT_TOUCH });
    assert.deepEqual(errors, []);
    assert.deepEqual(sent, []);
    assert.deepEqual(streams, []);
    console.log('PASS checks stayed on loopback with no writes or model requests');
  } else if (process.env.CHECK_DISPLAY) {
    const { checkDisplay } = await import('./cloud_browser_chat_display.mjs');
    await checkDisplay({ page, sessions, books, button, snap, url, root, changeGeneration: () => { generation = '2'; } });
    assert.deepEqual(errors, []);
    assert.deepEqual(sent, []);
    assert.deepEqual(streams, []);
    console.log('PASS display changes never send a message or leave loopback');
  } else {
  await page.goto(url + '/ai');
  await input().fill('**书中有多个地方值得继续思考。**'.repeat(6));
  for (const width of [320, 620, 390]) {
    await page.setViewportSize({ width, height: 844 });
    await page.waitForFunction(() => {
      const el = document.querySelector('[data-testid="ai-chat-input"]');
      return el && el.clientWidth && el.nextElementSibling.style.width === el.clientWidth + 'px';
    });
  }
  console.log('PASS wrapped Markdown mirror matches textarea at 320, 620, 390 px');
  await input().fill('全局空稿');
  const book = page.getByTestId('ai-book-select');
  const chooseBook = async (value) => {
    if (!await book.isVisible()) await page.locator('summary[aria-label="添加引用、附图或关联书籍"]').click();
    await book.selectOption(value);
  };
  await chooseBook('a');
  await input().fill('甲书空稿');
  await chooseBook('b');
  await input().fill('乙书空稿');
  await chooseBook('a');
  await expectText(input(), '甲书空稿');
  await choose('a1');
  await choose('a2');
  await input().fill('待核对的新问题');
  await phoneTurn('a2', '全局会话里的手机回复');
  await visibleReview();
  assert(await page.getByTestId('ai-chat-send-btn').isDisabled());
  await expectText(input(), '待核对的新问题');
  await snap('global-remote-draft');
  await button('沿当前显示的分支继续').click();
  assert(await page.getByTestId('ai-chat-send-btn').isEnabled());
  await input().fill('');
  await choose('a1');
  console.log('PASS global sync keeps a draft and waits for review before continuing the remote turn');
  await input().fill('在原会话写');
  await page.goto(url + '/ai');
  await expectText(input(), '在原会话写');
  await page.waitForURL('**/ai?session=a1');
  await blank();
  await expectText(input(), '甲书空稿');
  await page.reload();
  await expectText(input(), '甲书空稿');
  await chooseBook('b');
  await expectText(input(), '乙书空稿');
  await chooseBook('');
  await expectText(input(), '全局空稿');
  await choose('a1');
  for (const [lib, gen] of [
    ['other', '1'],
    ['demo', '2'],
  ]) {
    libraryId = lib;
    generation = gen;
    await page.reload();
    await expectText(input(), '');
  }
  libraryId = 'demo';
  generation = '1';
  await page.reload();
  await expectText(input(), '在原会话写');
  console.log(
    'PASS app tab and explicit new, same book title, same IDs across libraries and restore generations',
  );
  const other = await context.newPage();
  await other.goto(url + '/ai?session=a1');
  await expectText(input(other), '在原会话写');
  await input().fill('甲页正在写');
  await other.getByText('另一页已修改或发送这份草稿。', { exact: false }).waitFor();
  await input(other).fill('乙页另写');
  await button('切换草稿 · 乙页另写').waitFor();
  await expectText(input(), '甲页正在写');
  await page.reload();
  await expectText(input(), '甲页正在写');
  await snap('copies');
  await button('切换草稿 · 乙页另写').click();
  await expectText(input(), '乙页另写');
  await page.reload();
  await expectText(input(), '乙页另写');
  await button('切换草稿 · 甲页正在写').click();
  await expectText(input(), '甲页正在写');
  await choose('a2', other);
  await other.close();
  await page.goto(url + '/ai');
  await page.waitForURL('**/ai?session=a1');
  await expectText(input(), '甲页正在写');
  console.log(
    'PASS two tabs, neither version overwritten, reload and explicit recovery, independent selected chat',
  );
  await page.evaluate(() => {
    const read = FileReader.prototype.readAsDataURL;
    FileReader.prototype.readAsDataURL = function (file) {
      window.finish = () => {
        FileReader.prototype.readAsDataURL = read;
        read.call(this, file);
      };
    };
  });
  await page
    .getByLabel('选择对话附图')
    .setInputFiles({ name: 'one.png', mimeType: 'image/png', buffer: Buffer.from('abc') });
  await page.locator('[data-chat-answer] p').evaluate((el) => {
    const r = document.createRange();
    r.selectNodeContents(el);
    getSelection().removeAllRanges();
    getSelection().addRange(r);
  });
  await button('引用选中文字').click();
  await button('移除引用').waitFor();
  await choose('b1');
  assert.equal(await button('移除引用').count(), 0);
  await page.evaluate(() => window.finish());
  await input().fill('乙书对话');
  await choose('a1');
  await expectText(input(), '甲页正在写');
  await button('移除引用').waitFor();
  const picture = page.getByAltText('待发送的图片');
  assert.equal(await picture.count(), 0);
  const bytes = 'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNk+M/wHwAF/gL+X2NDWQAAAABJRU5ErkJggg==';
  const pickImage = async () => {
    await page.getByLabel('选择对话附图').setInputFiles({
      name: 'single.png', mimeType: 'image/png', buffer: Buffer.from(bytes, 'base64'),
    });
    await picture.waitFor();
    assert.equal(await picture.getAttribute('src'), 'data:image/png;base64,' + bytes);
  };
  await pickImage();
  await choose('a2');
  assert.equal(await button('移除引用').count(), 0);
  assert.equal(await picture.count(), 0);
  await choose('a1');
  await picture.waitFor();
  await button('移除引用').waitFor();
  assert.equal(sent.length, 0);
  assert.equal(streams.length, 0);
  assert(!(await page.evaluate(() => JSON.stringify([localStorage, sessionStorage]))).includes(bytes));
  await snap('restored');
  console.log('PASS delayed file read cannot replace a restored attachment, A-B-A keeps the image and reference only in this page');
  sessions[0].messages.push({ role: 'assistant', id: 'sibling', content: '其他设备的分支', parent: 0 });
  sessions[0].revision = 2;
  sessions[0].leaves = [1, 2];
  await notifySession();
  await visibleReview();
  assert(await page.getByTestId('ai-chat-send-btn').isDisabled());
  assert.equal(await button('移除引用').count(), 0);
  await expectText(input(), '甲页正在写');
  await button('上一版本').click();
  await page.waitForFunction(() => !document.querySelector('[data-testid=ai-chat-send-btn]').disabled);
  assert.equal(sessions[0].activeTip, 1);
  assert(await page.getByTestId('ai-chat-send-btn').isEnabled());
  await picture.waitFor();
  await button('移除引用').waitFor();
  console.log('PASS a remote sibling needs review and cannot inherit the original branch attachments');
  sessions[0].messages.pop();
  sessions[0].revision = 3;
  delete sessions[0].leaves;
  delete sessions[0].activeTip;
  await blank();
  await expectText(input(), '甲书空稿');
  await page.getByTestId('ai-chat-send-btn').click();
  for (let n = 0; n < 200 && !release; n++) await page.waitForTimeout(20);
  assert(release, 'first write received');
  await input().fill('第一轮提交时补写的追问');
  release();
  await page.waitForURL('**/ai?session=ai_*');
  await expectText(input(), '第一轮提交时补写的追问');
  await page.getByTestId('ai-chat-send-btn').waitFor();
  assert.equal(sent[0].payload.messages.at(-1).content, '甲书空稿');
  assert.equal(streams.length, 1);
  assert(!JSON.stringify(streams).includes('追问'));
  await blank();
  await expectText(input(), '');
  await choose('a1');
  console.log(
    'PASS text typed during first write moves to its created thread, never the outbound turn or a blank chat',
  );
  await page.goto(url + '/read/a');
  await page.waitForFunction(
    () => document.querySelector('iframe')?.contentWindow.reader?.view?.lastLocation?.cfi,
  );
  await page.evaluate(() => {
    const w = document.querySelector('iframe').contentWindow,
      view = w.reader.view;
    const { doc, index } = view.renderer.getContents()[0],
      range = doc.createRange();
    range.setStart(doc.querySelector('p').firstChild, 2);
    range.setEnd(doc.querySelector('p').firstChild, 35);
    w.flutter_inappwebview.callHandler('onSelectionEnd', {
      text: range.toString(),
      cfi: view.getCFI(index, range),
      left: 0.1,
      bottom: 0.3,
    });
  });
  await button('问 AI').click();
  await expectText(inside(), '甲页正在写');
  await button('移除选文').waitFor();
  const picker = page.getByLabel('本书对话');
  await picker.selectOption('a2');
  await expectText(inside(), '');
  assert.equal(await button('移除选文').count(), 0);
  await inside().fill('另一个话题');
  await picker.selectOption('a1');
  await expectText(inside(), '甲页正在写');
  await button('移除选文').waitFor();
  await pickImage();
  await picker.selectOption('a2');
  assert.equal(await picture.count(), 0);
  await picker.selectOption('a1');
  await picture.waitFor();
  await button('移除选文').waitFor();
  await snap('book-restored');
  const remoteDraft = await phoneTurn('a1', '书内有草稿时的手机回复');
  await visibleReview();
  assert(await page.getByTestId('inbook-ai-send-btn').isDisabled());
  await expectText(inside(), '甲页正在写');
  await picture.waitFor();
  await button('移除选文').waitFor();
  await snap('book-remote-draft');
  await button('沿当前显示的分支继续').click();
  assert.equal(sent.length, 1);

  reject = true;
  await page.evaluate(async () => {
    (await import('/src/api/sessionChoice.ts')).rememberChat('a', 'a2');
  });
  await page.getByTestId('inbook-ai-send-btn').click();
  await page.getByText('此会话已在别处更新，请核对后继续。').waitFor();
  assert.equal(await picker.inputValue(), 'a1');
  await expectText(inside(), '甲页正在写');
  assert.match(sent[1].payload.messages.at(-1).content, /^「.+」\n甲页正在写$/s);
  assert.equal(sent[1].payload.revision, remoteDraft.revision);
  assert.equal(sent[1].payload.continueFrom, remoteDraft.tip);
  assert.equal(sent[1].payload.messages.at(-2).content, '书内有草稿时的手机回复');
  assert.equal(sent[1].payload.messages.at(-1).upload, bytes);
  await picture.waitFor();
  await button('移除选文').waitFor();
  assert.equal(sent.length, 2);
  assert.equal(streams.length, 1);
  await snap('conflict');
  await picker.selectOption('a2');
  await expectText(inside(), '另一个话题');
  await page.reload();
  await page.getByTitle('书内 AI 对话', { exact: true }).click();
  await expectText(inside(), '另一个话题');
  release = undefined;
  reject = false;
  await page.getByTestId('inbook-ai-send-btn').click();
  for (let n = 0; n < 200 && !release; n++) await page.waitForTimeout(20);
  assert(release, 'reader write arrived');
  const toggle = page.getByTestId('epub-ai-btn');
  await button('关闭书内 AI 对话').click();
  await inside().waitFor({ state: 'detached' });
  await toggle.click();
  await expectText(inside(), '另一个话题');
  await picker.selectOption('a1');
  await expectText(inside(), '甲页正在写');
  const ack = page.waitForResponse((response) => response.url().endsWith('/api/ai/sessions/a2'));
  release();
  await ack;
  await page.getByText('回答a1', { exact: true }).waitFor();
  await expectText(inside(), '甲页正在写');
  assert.equal(await picker.inputValue(), 'a1');
  assert.equal(streams.length, 1);
  assert.equal(sent[2].id, 'a2');
  await picker.selectOption('a2');
  await expectText(inside(), '');
  console.log(
    'PASS closing and reopening before a write completes cannot redirect its result or consume another draft',
  );
  await picker.selectOption('a1');
  await expectText(inside(), '甲页正在写');
  assert.equal(await picture.count(), 0);
  assert.equal(await button('移除选文').count(), 0);
  console.log('PASS reader and global share the conversation, 409 keeps input and attachments, reload drops private excerpts');
  await picker.selectOption('a2');
  await expectText(inside(), '');
  const idle = await phoneTurn('a2', '空闲书内会话里的手机回复');
  assert.equal(await button('沿当前显示的分支继续').count(), 0);
  await pickImage();
  const send = page.getByTestId('inbook-ai-send-btn');
  assert(await send.isEnabled());
  const model = page.getByLabel('本次对话模型');
  await model.selectOption('["local","gpt-3.5-turbo"]');
  await send.click();
  await page.getByText(/当前模型无法处理图片/).waitFor();
  await picture.waitFor();
  assert.equal(sent.length, 3);
  assert.equal(streams.length, 1);
  await snap('unsupported');
  await model.selectOption('["local","picture"]');
  release = undefined;
  reject = false;
  await send.click();
  for (let n = 0; n < 200 && !release; n++) await page.waitForTimeout(20);
  assert(release, 'single image arrived at the chat endpoint');
  assert.equal(sent[3].payload.revision, idle.revision);
  assert.equal(sent[3].payload.continueFrom, idle.tip);
  assert.equal(sent[3].payload.messages.at(-2).content, '空闲书内会话里的手机回复');
  assert.equal(sent[3].payload.messages.at(-1).content, '已附图片');
  assert.equal(sent[3].payload.messages.at(-1).upload, bytes);
  release();
  await picture.waitFor({ state: 'detached' });
  await send.waitFor();
  assert.equal(streams.length, 2);
  assert.equal(streams.at(-1).model, 'picture');
  // The HTTP client transmits just the new question. The service loads its
  // parent chain from exactly the revision accepted by the preceding PUT.
  assert.equal(streams.at(-1).sessionId, 'a2');
  assert.equal(streams.at(-1).revision, idle.revision + 1);
  assert.deepEqual(streams.at(-1).messages, [{ role: 'user', content: '已附图片' }]);
  console.log('PASS in-book sync waits with selection, image and text, follows idle updates with the current revision, transcript and tip');
  assert.equal(streams.at(-1).sendImage, true);
  assert(!JSON.stringify(streams).includes(bytes));
  console.log('PASS image alone is sent once on explicit action, text-only model leaves it untouched, no external traffic');
  await picker.selectOption('a1');
  await expectText(inside(), '甲页正在写');
  await pickImage();
  const deleted = async (id) => {
    sessions.splice(sessions.findIndex((s) => s.id === id), 1);
    await page.evaluate((sessionId) => window.events.dispatchEvent(
      new MessageEvent('sync', {
        data: JSON.stringify({ changes: [{ type: 'ai.deleted', sessionId }], sourceDevice: 'test' }),
      }),
    ), id);
  };
  await deleted('b1');
  await picture.waitFor();
  await expectText(inside(), '甲页正在写');
  await deleted('a1');
  await picture.waitFor({ state: 'detached' });
  assert.equal(await inside().inputValue(), '');
  assert.equal(streams.length, 2);
  assert.deepEqual(errors, []);
  console.log('PASS a deletion receipt from another tab clears only the deleted conversation');
  await page.setViewportSize({ width: 320, height: 390 });
  await button('管理本书会话').click();
  const manager = page.getByRole('dialog', { name: '管理本书对话', exact: true });
  await manager.getByRole('button', { name: '管理会话 会话a2' }).click();
  await manager.getByRole('button', { name: '标题与标签' }).click();
  const editor = page.getByRole('dialog', { name: '标题与标签', exact: true });
  await editor.getByLabel('对话标题').waitFor();
  await page.keyboard.press('Escape');
  await editor.waitFor({ state: 'detached' });
  await manager.waitFor();
  await snap('book-manager-small');
  await page.keyboard.press('Escape');
  await manager.waitFor({ state: 'detached' });
  await inside().waitFor();
  assert.equal(streams.length, 2);
  assert.deepEqual(errors, []);
  console.log('PASS 320x390 book history and nested title editor close one level per Escape');

  }
} catch (error) {
  console.error(
    page?.url(),
    await page
      ?.getByTestId('ai-book-select')
      .inputValue({ timeout: 200 })
      .catch(() => ''),
    errors,
    await page
      ?.locator('body')
      .innerText()
      .catch(() => ''),
  );
  throw error;
} finally {
  await browser?.close();
  await server?.close();
  await rm(root, { recursive: true, force: true });
}

// Temporary Vite only. No account, model, or existing service required.
import assert from 'node:assert/strict';
import { revealReaderToolbar } from './cloud_browser_reader_tools.mjs';
import { mkdtemp, rm } from 'node:fs/promises';
import { tmpdir } from 'node:os';
import { join, resolve } from 'node:path';
import { createServer } from '../web_client/node_modules/vite/dist/node/index.js';
import { epub } from './cloud_browser_epub_fixture.mjs';
import { createMockState } from './cloud_browser_mock_state.mjs';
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
    server: { host: '127.0.0.1', port: 0, proxy: false, hmr: false, watch: null },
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
  const mockEvents = () => {
    window.EventSource = class extends EventTarget {
      constructor() {
        super();
        window.events = this;
      }
      close() {}
    };
  };
  await context.addInitScript(mockEvents);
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
    serviceId: 'local', model: 'picture',
    messages: [
      { role: 'user', id: 'u', content: '问题' + id },
      { role: 'assistant', id: 'a', content: '回答' + id },
    ],
  }));
  let release,
    reject = false;
  // A 32-pixel blue square with a yellow circle, visible in both thumbnails
  // and history. Some decoders report dimensions for a damaged PNG.
  const bytes = 'iVBORw0KGgoAAAANSUhEUgAAACAAAAAgCAIAAAD8GO2jAAAAWElEQVR42mMQSN9MU8QwasGoBXSz4MsBEzRENQswjSbJGgZKTCfGDgYKTSdoBwPlpuO3Y4AsINV0PHaMWjBiLRj6+YAeRQU9Cjt6FNf0qHBGK/1RCwbcAgAuFWZMqGINLwAAAABJRU5ErkJggg==';
  const savedImages = new Map();
  let stateRevision = 0;
  const mockState = createMockState((revision) => { stateRevision = revision; });
  const handleRequest = async (route) => {
    const req = route.request(),
      u = new URL(req.url()),
      path = u.pathname;
    if (u.origin !== url) {
      errors.push('external: ' + u.origin);
      return route.abort();
    }
    if (!path.startsWith('/api/')) return route.continue();
    if (path === '/api/web/state') {
      assert(!req.postData()?.includes(bytes), 'draft updates must not contain the pending picture');
      return mockState(route);
    }
    if (path === '/api/ai/attachment') {
      const key = ['sessionId', 'revision', 'position', 'part'].map((name) => u.searchParams.get(name)).join('/');
      const image = savedImages.get(key);
      if (!image || u.searchParams.get('libraryId') !== libraryId || u.searchParams.get('generation') !== generation)
        return route.fulfill({ status: 404 });
      return route.fulfill({ contentType: 'image/png', body: Buffer.from(image, 'base64') });
    }
    if (path === '/api/auth/me') {
      const deviceId = req.frame().page().context() === context ? 'test' : 'peer';
      return route.fulfill({ json: { deviceId, libraryId, generation } });
    }
    if (path === '/api/services/config')
      return route.fulfill({
        json: {
          translate: { provider: 'ai', baseUrl: '', sourceLang: 'auto', targetLang: 'zh', defaultMode: 'off', stackedMobile: true },
          tts: { engine: 'browser', baseUrl: '', model: '', voice: '', speed: 1 },
          ...(process.env.CHECK_CHAT_UI && { search: { baseUrl: url + '/never-search' } }),
          ai: {
            activeProviderId: 'local',
            ...(process.env.CHECK_CHAT_UI && {
              taskDefaults: { webAgent: { id: 'retired', model: 'offline' } },
            }),
            providers: [{
              id: 'local', name: '合成服务', model: 'picture', models: ['gpt-3.5-turbo'],
              protocol: 'openai', baseUrl: url + '/never-contacted',
            }],
          },
        },
      });
    if (path === '/api/ai/passage-discussions') return route.fulfill({ json: { questions: [] } });
    if (path === '/api/ai/turns') return route.fulfill({ json: { turns: [] } });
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
      throw Error('A question must be submitted with its task');
    }
    if (path === '/api/ai/chat/stream') {
      const { sessionWrite: payload, ...task } = req.postDataJSON();
      const id = task.sessionId;
      assert.match(task.submissionId, /^[0-9a-f]{32}$/);
      assert(payload && payload.messages.at(-1).role === 'user');
      sent.push({ id, payload });
      if (reject)
        return route.fulfill({ status: 409, json: { error: 'conversation_changed', message: '会话已变化' } });
      await new Promise((resolve) => {
        release = resolve;
      });
      const revision = (payload.revision ?? 0) + 1;
      const messages = payload.messages.map(({ upload, ...message }, position) => {
        if (!upload) return message;
        const ref = { sessionId: id, revision, position, part: 0 };
        savedImages.set(Object.values(ref).join('/'), upload);
        return { ...message, images: [ref] };
      });
      const saved = { ...payload, id, revision, messages };
      const index = sessions.findIndex((s) => s.id === id);
      if (index < 0) sessions.push(saved);
      else sessions[index] = saved;
      const started = { requestId: 'r' + revision, submissionId: task.submissionId, revision, session: saved };
      if (process.env.CHECK_CONVERSATION) return route.fulfill({ json: started });
      streams.push(task);
      return route.fulfill({
        contentType: 'text/event-stream',
        body: 'event: started\ndata: ' + JSON.stringify(started) + '\n\nevent: done\ndata: {"text":"完成","citations":[]}\n\n',
      });
    }
    if (path.endsWith('.epub')) return route.fulfill({ contentType: 'application/epub+zip', body: epub });
    if (/^\/api\/books\/[ab]$/.test(path))
      return route.fulfill({ json: books.find((b) => b.bookKey === path.at(-1)) });
    if (path.endsWith('/opened'))
      return route.fulfill({ json: { lastReadAtIso: new Date().toISOString() } });
    if (path.endsWith('/reading-time'))
      return route.fulfill({ json: { ok: true, seq: 1, totalReadingSeconds: 30 } });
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
  };
  await context.route('**/*', handleRequest);
  const button = (name, p = page) => p.getByRole('button', { name, exact: true });
  const input = (p = page) => p.getByTestId('ai-chat-input');
  const inside = () => page.getByTestId('inbook-ai-input');
  const choose = async (id, p = page) => {
    await button('会话列表', p).click();
    await p.locator('[data-chat-session="' + id + '"]').getByText('会话' + id, { exact: true }).click();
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
  const flush = (p = page) => p.evaluate(async () => (await import('/src/api/cloudState.ts')).cloudState.flush());
  const notifyState = (p) => p.evaluate((revision) => {
    window.events.dispatchEvent(new MessageEvent('web-state', {
      data: JSON.stringify({ revision, sourceTab: 'other' }),
    }));
  }, stateRevision);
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
    await page.waitForURL('**/ai?session=');
    // React may commit the new draft after the navigation event.
    await page.locator('.anx-conversation-heading .anx-chat-title').filter({ hasText: '新会话' }).waitFor();
    assert.equal(await page.getByTestId('ai-book-select').inputValue(), '');
    assert.equal(await page.getByTestId('ai-scope-select').inputValue(), 'general');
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
  if (process.env.CHECK_REPLY_FORMAT) {
    const { checkReplyFormat } = await import('./cloud_browser_reply_format.mjs');
    await checkReplyFormat({ page, sessions, snap, url, flush, touch: !!process.env.CHECK_CHAT_TOUCH });
    assert.deepEqual(errors, []);
    assert.deepEqual(sent, []);
    assert.deepEqual(streams, []);
    console.log('PASS reply formatting stayed on loopback with no model requests');
  } else if (process.env.CHECK_BACKGROUND) {
    const { checkBackgroundReply } = await import('./cloud_browser_background_reply.mjs');
    await checkBackgroundReply({ page, url, sessions, notifySession });
    assert.deepEqual(errors, []);
  } else if (process.env.CHECK_CHAT_UI) {
    const { checkChatUi } = await import('./cloud_browser_chat_ui.mjs');
    await checkChatUi({ page, sessions, button, snap, url, blank, expectText, touch: !!process.env.CHECK_CHAT_TOUCH });
    assert.deepEqual(errors, []);
    assert.deepEqual(sent, []);
    assert.deepEqual(streams, []);
    console.log('PASS checks stayed on loopback with no writes or model requests');
  } else if (process.env.CHECK_CONVERSATION) {
    const { checkConversation } = await import('./cloud_browser_conversation.mjs');
    await checkConversation({ page, sessions, books, button, snap, url, root, flush, sent, save: () => release() });
    assert.deepEqual(errors, []);
    assert.deepEqual(streams, []);
    console.log('PASS all questions and stream events were synthetic and stayed on loopback');
  } else if (process.env.CHECK_DISPLAY) {
    const { checkDisplay } = await import('./cloud_browser_chat_display.mjs');
    await checkDisplay({ page, sessions, books, button, snap, url, root, flush, notifyState, changeGeneration: () => { generation = '2'; } });
    assert.deepEqual(errors, []);
    assert.deepEqual(sent, []);
    assert.deepEqual(streams, []);
    console.log('PASS display changes never send a message or leave loopback');
  } else {
  for (const id of ['free', 'library']) {
    sessions.push({
      ...sessions[0], id, title: '会话' + id, bookKey: null, scope: id === 'free' ? 'general' : 'library',
      messages: [
        { role: 'user', id: id + '-q', content: '问题' + id },
        { role: 'assistant', id: id + '-a', content: '回答' + id },
      ],
    });
  }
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
    if (!await book.isVisible()) await page.locator('.anx-chat-add > summary').click();
    await book.selectOption(value);
  };
  // Start typing immediately. The selected book must own that first
  // keystroke even when the router has yet to render its new URL.
  await chooseBook('a');
  await input().fill('甲书空稿');
  await chooseBook('b');
  await input().fill('乙书空稿');
  await chooseBook('a');
  await expectText(input(), '甲书空稿');
  await chooseBook('b');
  await expectText(input(), '乙书空稿');
  await chooseBook('');
  await expectText(input(), '全局空稿');
  console.log('PASS immediate typing after choosing or unlinking a book preserves each unsent draft');
  await choose('free');
  await input().fill('独立对话的下一问');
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
  await input().fill('另一个话题');
  await choose('a1');
  console.log('PASS global sync keeps a draft and waits for review before continuing the remote turn');
  await input().fill('在原会话写');
  await flush();
  await page.getByRole('link', { name: 'AI 会话', exact: true }).click();
  await page.waitForURL('**/ai');
  await expectText(input(), '全局空稿');
  assert.equal(await page.locator('[data-chat-row]').count(), 0);
  assert.equal(await page.getByTestId('ai-scope-select').inputValue(), 'general');
  await choose('free');
  await expectText(input(), '独立对话的下一问');
  assert.equal(await book.inputValue(), '');
  await choose('a1');
  await expectText(input(), '在原会话写');
  await blank();
  await expectText(input(), '全局空稿');
  await chooseBook('a');
  await expectText(input(), '甲书空稿');
  await flush();
  await page.reload();
  await expectText(input(), '甲书空稿');
  await chooseBook('b');
  await expectText(input(), '乙书空稿');
  await chooseBook('');
  await expectText(input(), '全局空稿');
  await choose('a1');
  await flush();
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
  const freshChat = async (id) => {
    const peer = await browser.newContext({ viewport: { width: 390, height: 844 } });
    peer.setDefaultTimeout(12500);
    await peer.addInitScript(mockEvents);
    await peer.route('**/*', handleRequest);
    const other = await peer.newPage();
    other.on('pageerror', (err) => errors.push(err.message));
    await other.goto(url + '/ai' + (id ? '?session=' + id : ''));
    return other;
  };
  const other = await freshChat('a1');
  await expectText(input(other), '在原会话写');
  await input().fill('甲页正在写');
  await flush();
  await notifyState(other);
  await other.getByText('其他窗口已修改或发送这份草稿。', { exact: false }).waitFor();
  await input(other).fill('乙页另写');
  await flush(other);
  await notifyState(page);
  await button('切换草稿 · 乙页另写').waitFor();
  await expectText(input(), '甲页正在写');
  await page.reload();
  await expectText(input(), '甲页正在写');
  await snap('copies');
  await button('切换草稿 · 乙页另写').click();
  await expectText(input(), '乙页另写');
  await flush();
  await page.reload();
  await expectText(input(), '乙页另写');
  await button('切换草稿 · 甲页正在写').click();
  await expectText(input(), '甲页正在写');
  await flush();
  await choose('library', other);
  await choose('a2', other);
  await expectText(input(other), '另一个话题');
  await flush(other);
  await other.context().close();
  await page.goto(url + '/ai');
  await page.waitForURL('**/ai');
  await expectText(input(), '全局空稿');
  assert.equal(await book.inputValue(), '');
  assert.equal(await page.getByTestId('ai-scope-select').inputValue(), 'general');
  assert.equal(await page.locator('[data-chat-row]').count(), 0);
  await choose('a1');
  await expectText(input(), '甲页正在写');
  console.log('PASS independent browser contexts, two cloud drafts, explicit selection after reload and independent new entries');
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
  const checkPicture = async (locator) => {
    const sample = await locator.evaluate(async (image) => {
      await image.decode();
      const canvas = document.createElement('canvas');
      canvas.width = canvas.height = 32;
      const ctx = canvas.getContext('2d');
      ctx.drawImage(image, 0, 0);
      const pixel = (x, y) => Array.from(ctx.getImageData(x, y, 1, 1).data);
      return [image.naturalWidth, image.naturalHeight, pixel(2, 2), pixel(16, 16)];
    });
    assert.deepEqual(sample, [32, 32, [16, 103, 179, 255], [244, 192, 52, 255]]);
  };
  const pickImage = async () => {
    await page.getByLabel('选择对话附图').setInputFiles({
      name: 'single.png', mimeType: 'image/png', buffer: Buffer.from(bytes, 'base64'),
    });
    await picture.waitFor();
    assert.equal(await picture.getAttribute('src'), 'data:image/png;base64,' + bytes);
    await checkPicture(picture);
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
  await flush();
  assert(!(await page.evaluate(async () => {
    const { cloudState } = await import('/src/api/cloudState.ts');
    return JSON.stringify([localStorage, sessionStorage, cloudState.keys().map((key) => cloudState.getItem(key))]);
  })).includes(bytes));
  const unsent = await freshChat('a1');
  await expectText(input(unsent), '甲页正在写');
  assert.equal(await unsent.getByAltText('待发送的图片').count(), 0);
  assert.equal(await button('移除引用', unsent).count(), 0);
  assert.equal(savedImages.size, 0);
  await unsent.context().close();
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
  await expectText(input(), '全局空稿');
  await chooseBook('a');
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
  assert.equal(sent[0].payload.bookKey, 'a');
  assert.equal(sent[0].payload.scope, 'whole_book');
  assert.equal(streams.length, 1);
  assert(!JSON.stringify(streams).includes('追问'));
  await blank();
  await expectText(input(), '全局空稿');
  await chooseBook('a');
  await expectText(input(), '');
  await choose('a1');
  console.log(
    'PASS text typed during first write moves to its created thread, never the outbound turn or a blank chat',
  );
  await page.goto(url + '/read/a');
  await page.waitForFunction(
    () => document.querySelector('iframe')?.contentWindow.reader?.view?.lastLocation?.cfi,
  );
  const excerpt = await page.evaluate(() => {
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
    return range.toString().trim();
  });
  await button('问 AI').click();
  const picker = page.getByLabel('本书对话');
  await expectText(inside(), '');
  await button('移除选文').waitFor();
  assert.equal(await picker.inputValue(), '');
  const passage = page.getByLabel('本轮选文');
  assert((await passage.textContent()).includes(excerpt));
  await inside().fill('选文要问的问题');
  await picker.selectOption('a2');
  await expectText(inside(), '选文要问的问题');
  await button('切换草稿 · 另一个话题').waitFor();
  assert((await passage.textContent()).includes(excerpt));
  await picker.selectOption('a1');
  await expectText(inside(), '选文要问的问题');
  await button('切换草稿 · 甲页正在写').waitFor();
  await button('切换草稿 · 乙页另写').waitFor();
  await button('移除选文').waitFor();
  // A separate attachment on an older draft must stay in that copy.
  await button('切换草稿 · 甲页正在写').click();
  await expectText(inside(), '甲页正在写');
  assert.equal(await passage.count(), 0);
  await pickImage();
  await button('切换草稿 · 选文要问的问题').click();
  await expectText(inside(), '选文要问的问题');
  assert.equal(await picture.count(), 0);
  await picker.selectOption('a2');
  await expectText(inside(), '选文要问的问题');
  await button('切换草稿 · 另一个话题').waitFor();
  assert.equal(await picture.count(), 0);
  await picker.selectOption('a1');
  await expectText(inside(), '选文要问的问题');
  await button('移除选文').waitFor();
  assert.equal(await picture.count(), 0);
  await pickImage();
  assert.equal(sent.length, 1);
  console.log('PASS Ask AI starts in a new book chat and carries only the chosen passage and question, preserving both older drafts');
  await snap('book-restored');
  const remoteDraft = await phoneTurn('a1', '书内有草稿时的手机回复');
  await visibleReview();
  assert(await page.getByTestId('inbook-ai-send-btn').isDisabled());
  await expectText(inside(), '选文要问的问题');
  await picture.waitFor();
  await button('移除选文').waitFor();
  await snap('book-remote-draft');
  await button('沿当前显示的分支继续').click();
  assert.equal(sent.length, 1);

  reject = true;
  // A different browser chooses a global session and then a book chat.
  // Neither action may redirect the open reader or its pending question.
  await flush();
  const peerChoice = await freshChat();
  await peerChoice.waitForURL('**/ai');
  await expectText(input(peerChoice), '全局空稿');
  await choose('free', peerChoice);
  await choose('a2', peerChoice);
  await flush(peerChoice);
  await peerChoice.context().close();
  await notifyState(page);
  assert.equal(await picker.inputValue(), 'a1');
  await page.getByTestId('inbook-ai-send-btn').click();
  await page.getByText('此会话已在别处更新，请核对后继续。').waitFor();
  assert.equal(await picker.inputValue(), 'a1');
  await expectText(inside(), '选文要问的问题');
  assert.equal(sent[1].payload.messages.at(-1).content, '「' + excerpt + '」\n选文要问的问题');
  assert.equal(sent[1].payload.revision, remoteDraft.revision);
  assert.equal(sent[1].payload.continueFrom, remoteDraft.tip);
  assert.equal(sent[1].payload.messages.at(-2).content, '书内有草稿时的手机回复');
  assert.equal(sent[1].payload.messages.at(-1).upload, bytes);
  await picture.waitFor();
  await button('移除选文').waitFor();
  assert.equal(sent.length, 2);
  assert.equal(streams.length, 1);
  await snap('conflict');
  await button('切换草稿 · 甲页正在写').click();
  await expectText(inside(), '甲页正在写');
  await picture.waitFor();
  assert.equal(await passage.count(), 0);
  await picker.selectOption('a2');
  await expectText(inside(), '另一个话题');
  assert.equal(await picture.count(), 0);
  await flush();
  await page.reload();
  await revealReaderToolbar(page);
  await page.getByTitle('书内 AI 对话', { exact: true }).click();
  await expectText(inside(), '');
  assert.equal(await picker.inputValue(), '');
  await picker.selectOption('a2');
  await expectText(inside(), '另一个话题');
  assert.equal(await passage.count(), 0);
  console.log('PASS re-entering the book starts a fresh chat while an explicit history choice restores its older draft');
  release = undefined;
  reject = false;
  await page.getByTestId('inbook-ai-send-btn').click();
  for (let n = 0; n < 200 && !release; n++) await page.waitForTimeout(20);
  assert(release, 'reader write arrived');
  const toggle = page.getByTestId('epub-ai-btn');
  await button('关闭书内 AI 对话').click();
  await inside().waitFor({ state: 'detached' });
  await revealReaderToolbar(page);
  await toggle.click();
  await expectText(inside(), '另一个话题');
  await picker.selectOption('a1');
  await expectText(inside(), '甲页正在写');
  const ack = page.waitForResponse((response) => response.url().endsWith('/api/ai/chat/stream'));
  release();
  await ack;
  await page.getByText('回答a1', { exact: true }).waitFor();
  await expectText(inside(), '甲页正在写');
  assert.equal(await picker.inputValue(), 'a1');
  assert.equal(streams.length, 2);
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
  await button('切换草稿 · 选文要问的问题').click();
  await expectText(inside(), '选文要问的问题');
  assert.equal(await picture.count(), 0);
  assert.equal(await passage.count(), 0);
  await button('切换草稿 · 甲页正在写').click();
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
  assert.equal(streams.length, 2);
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
  assert.equal(streams.length, 3);
  assert.equal(streams.at(-1).model, 'picture');
  // The session write contains the single upload. The model task carries
  // only the new question and the expected revision of its parent chain.
  assert.equal(streams.at(-1).sessionId, 'a2');
  assert.equal(streams.at(-1).revision, idle.revision);
  assert.deepEqual(streams.at(-1).messages, [{ role: 'user', content: '已附图片' }]);
  console.log('PASS in-book sync waits with selection, image and text, follows idle updates with the current revision, transcript and tip');
  assert.equal(streams.at(-1).sendImage, true);
  assert(!JSON.stringify(streams).includes(bytes));
  assert.equal(savedImages.size, 1);
  await flush();
  const reopened = await freshChat('a2');
  await reopened.waitForFunction(() => {
    const image = document.querySelector('img[alt="对话附图"]');
    return image?.src.includes('/api/ai/attachment?');
  });
  await checkPicture(reopened.getByAltText('对话附图'));
  assert.equal(await reopened.getByAltText('待发送的图片').count(), 0);
  if (process.env.EVIDENCE) await reopened.screenshot({ path: join(process.env.EVIDENCE, 'chat-history-image.png') });
  assert.equal(streams.length, 3);
  await flush(reopened);
  await reopened.context().close();
  await notifyState(page);
  assert.equal(await picker.inputValue(), 'a2');
  console.log('PASS new browser restores the sent image from chat history, never from draft storage');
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
  await flush();
  const remembered = await freshChat();
  await remembered.waitForURL('**/ai');
  await expectText(input(remembered), '全局空稿');
  await choose('free', remembered);
  await expectText(input(remembered), '独立对话的下一问');
  await remembered.context().close();
  assert.equal(streams.length, 3);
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
  await snap('book-more-small');
  await page.keyboard.press('Escape');
  await manager.locator('dialog').waitFor({ state: 'detached' });
  await snap('book-manager-small');
  await page.keyboard.press('Escape');
  await manager.waitFor({ state: 'detached' });
  await inside().waitFor();
  assert.equal(streams.length, 3);
  assert.deepEqual(errors, []);
  console.log('PASS 320x390 book history and nested title editor close one level per Escape');

  await flush();
  await page.goto(url + '/ai?session=a2');
  await input().fill('断线前的文字');
  await flush();
  await pickImage();
  await context.setOffline(true);
  await button('重新连接').waitFor();
  assert.equal(await input().count(), 0);
  await context.setOffline(false);
  await expectText(input(), '断线前的文字');
  await picture.waitFor();
  assert.equal(await picture.getAttribute('src'), 'data:image/png;base64,' + bytes);
  await checkPicture(picture);
  await page.getByAltText('对话附图').waitFor();
  await button('移除附图').click();
  await page.reload();
  await expectText(input(), '断线前的文字');
  assert.equal(await picture.count(), 0);
  assert.equal(streams.length, 3);
  assert.equal(sent.length, 4);
  assert.deepEqual(errors, []);
  console.log('PASS same-page reconnect recovers the unsent picture and text without replaying, removal and reload keep it detached');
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

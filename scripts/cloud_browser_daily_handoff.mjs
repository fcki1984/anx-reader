// Driven by cloud_daily_handoff_test.dart against its disposable loopback library.
// Vite serves the same React sources and Foliate assets as cloud_browser_handoff.
import assert from 'node:assert/strict';
import { mkdir, mkdtemp, rm } from 'node:fs/promises';
import { tmpdir } from 'node:os';
import path from 'node:path';
import { setTimeout as delay } from 'node:timers/promises';
import { createServer } from '../web_client/node_modules/vite/dist/node/index.js';

const { chromium } = await import(process.env.PLAYWRIGHT || 'playwright-core');
const port = Number(process.env.ANX_SYNTHETIC_PORT);
const key = process.env.ANX_SYNTHETIC_BOOK;
const library = process.env.ANX_SYNTHETIC_LIBRARY;
const password = process.env.ANX_SYNTHETIC_PW;
const evidence = process.env.EVIDENCE;
const stage = process.argv[2];
assert(['start', 'return'].includes(stage));
assert(Number.isInteger(port) && port > 0 && port <= 65535 && library && password);
assert.match(key, /^md5:[a-f0-9]{32}$/);
const base = 'http://127.0.0.1:' + port;
const dir = await mkdtemp(path.join(tmpdir(), 'anx-daily-web-'));
const quote = '潮声停了，灯塔还亮着。';
const errors = [];
let vite, browser, page;
async function wait(check, label) {
  const end = Date.now() + 20000;
  while (Date.now() < end) {
    if (await check()) return;
    await delay(120);
  }
  throw Error('Timed out waiting for ' + label);
}
const button = (name) => page.getByRole('button', { name, exact: true });
const snap = async (name) => {
  if (!evidence) return;
  await mkdir(evidence, { recursive: true });
  await page.screenshot({ path: path.join(evidence, stage + '-' + name + '.png') });
};
const state = () =>
  page.evaluate(async (key) => {
    const { api, outbox } = await import('/src/api/client.ts');
    return {
      book: await api.getBook(key),
      notes: (await api.listBookNotes(key)).notes,
      sessions: (await api.listAiSessions({ archived: true })).sessions,
      pending: outbox.pending().map((r) => r.kind),
    };
  }, key);
const visible = (text) =>
  page.waitForFunction((text) => {
    const view = document.querySelector('iframe')?.contentWindow.reader?.view;
    return view?.renderer
      ?.getContents?.()
      .some(
        (c) =>
          c.doc.body.innerText.includes(text) && c.doc.querySelector('p')?.getBoundingClientRect().width > 0,
      );
  }, text);
// Use a DOM range in the live chapter and Foliate's CFI generator, then
// exercise the native bridge callback and actual reader buttons.
async function select(action) {
  const cfi = await page.evaluate((quote) => {
    const w = document.querySelector('iframe').contentWindow;
    const view = w.reader.view;
    const c = view.renderer.getContents().find((r) => r.doc.body.innerText.includes(quote));
    const r = c.doc.createRange();
    r.selectNodeContents(c.doc.querySelector('p').firstChild);
    const cfi = view.getCFI(c.index, r);
    if (r.toString() !== quote) throw Error('Wrong selected passage');
    w.flutter_inappwebview.callHandler('onSelectionEnd', {
      text: r.toString(),
      cfi,
      left: 0.15,
      bottom: 0.42,
    });
    return cfi;
  }, quote);
  assert.match(cfi, /^epubcfi\(\/6\/6/);
  await button(action).click();
  return cfi;
}
async function answered(text) {
  await page.locator('[data-chat-answer]').filter({ hasText: text }).waitFor();
  await wait(
    async () => await page.locator('button[title="保留原回答，再生成一份"]').last().isEnabled(),
    'committed assistant reply',
  );
}
async function ask(question, answer) {
  await page.getByTestId('inbook-ai-input').fill(question);
  await page.getByTestId('inbook-ai-send-btn').click();
  await answered(answer);
}
async function preview() {
  const before = (await state()).book.lastReadPosition;
  await page.getByTestId('inbook-ai-citation-1').first().click();
  const dialog = page.getByRole('dialog', { name: '出处预览' });
  await dialog.getByText(quote, { exact: true }).waitFor();
  await snap('citation');
  await dialog.getByRole('button', { name: '关闭', exact: true }).click();
  await dialog.waitFor({ state: 'hidden' });
  await delay(1100);
  assert.equal((await state()).book.lastReadPosition, before);
}
try {
  vite = await createServer({
    root: path.resolve('web_client'),
    cacheDir: path.join(dir, 'cache'),
    server: { host: '127.0.0.1', port: 0, watch: null, hmr: false, proxy: { '/api': { target: base } } },
    logLevel: 'error',
  });
  await vite.listen();
  const origin = 'http://127.0.0.1:' + vite.httpServer.address().port;
  browser = await chromium.launch({
    executablePath: process.env.CHROME,
    args: [
      '--no-sandbox',
      '--disable-gpu',
      '--disable-background-networking',
      '--host-resolver-rules=MAP * ~NOTFOUND, EXCLUDE 127.0.0.1',
    ],
  });
  console.log('Chromium', browser.version(), stage);
  const context = await browser.newContext({
    viewport: { width: 1180, height: 840 },
    reducedMotion: 'reduce',
  });
  context.setDefaultTimeout(18000);
  context.on('page', (p) => {
    p.on('pageerror', (err) => errors.push(err.message));
    p.on('request', (req) => {
      const u = new URL(req.url());
      if (u.protocol.startsWith('http') && u.origin !== origin) errors.push('unexpected external request');
    });
    p.on('response', (res) => {
      const pathname = new URL(res.url()).pathname;
      if (pathname.startsWith('/api/ai/') && !res.ok()) console.log('AI request', pathname, res.status());
    });
  });
  page = await context.newPage();
  await page.goto(origin);
  await page.locator('input[type=password]').fill(password);
  await page.locator('form button[type=submit]').click();
  await page.getByRole('navigation', { name: '主导航' }).waitFor();
  const me = await page.evaluate(() => fetch('/api/auth/me').then((r) => r.json()));
  assert.equal(me.libraryId, library);
  const initial = await state();
  assert.equal(initial.book.readingPercentage, stage === 'start' ? 0.42 : 0.88);
  await page.getByRole('button').filter({ hasText: '灯塔日记' }).first().click();
  if (stage === 'start') {
    assert.equal(initial.notes.length, 0);
    assert.equal(initial.sessions.length, 0);
    await visible('手机停在渡口这一章。');
    await snap('phone-chapter');
    console.log('PASS Chromium resumed the phone position and rendered chapter 2');
    await page.getByTitle('目录与书签', { exact: true }).click();
    await page.locator('aside button').filter({ hasText: '灯塔' }).last().click();
    await visible(quote);
    const anchor = await select('写想法');
    const reader = page.url();
    // The browser is offline while writing. Reopen this tab online for assets
    // and auth, with writes still held, and verify the persisted outbox first.
    await context.setOffline(true);
    await page.waitForFunction(() => !navigator.onLine);
    await page.getByTestId('thought-input').fill('网页写下的想法');
    await button('发送想法').click();
    const queued = () =>
      page.evaluate(async () => (await import('/src/api/client.ts')).outbox.pending().map((p) => p.kind));
    await wait(async () => (await queued()).includes('notes'), 'offline post');
    await delay(5300);
    await page.evaluate(() => dispatchEvent(new Event('pagehide')));
    await wait(async () => (await queued()).includes('reading-time'), 'offline time');
    const stored = await page.evaluate(async () => {
      const pending = (await import('/src/api/client.ts')).outbox.pending();
      return {
        anchor: pending.find((p) => p.kind === 'notes')?.body.cfi,
        seconds: pending
          .filter((p) => p.kind === 'reading-time')
          .reduce((n, p) => n + p.body.deltaSeconds, 0),
      };
    });
    assert.equal(stored.anchor, anchor);
    assert(stored.seconds >= 5);
    await snap('offline');
    await page.close();
    let hold = true;
    await context.route('**/api/**', (route) => {
      if (hold && !['GET', 'HEAD'].includes(route.request().method()))
        return route.fulfill({ status: 503, body: 'temporarily unavailable' });
      return route.continue();
    });
    await context.setOffline(false);
    page = await context.newPage();
    await page.goto(reader);
    await visible(quote);
    assert((await queued()).includes('notes'));
    assert.equal((await state()).notes.length, 0);
    hold = false;
    await page.evaluate(() => dispatchEvent(new Event('online')));
    await wait(async () => (await state()).notes.length === 1, 'replayed thought');
    await wait(async () => (await queued()).length === 0, 'drained queue');
    const replay = await state();
    assert.equal(replay.notes[0].cfi, anchor);
    assert.equal(replay.notes[0].content, quote);
    assert(replay.book.totalReadingSeconds >= 18 + stored.seconds);
    assert.match(replay.book.lastReadPosition, /^epubcfi\(\/6\/6/);
    console.log(
      'PASS browser reopened with held writes, replayed one offline post, recovered its exact CFI, position and time',
    );
    await select('写想法');
    await page.getByText('网页写下的想法', { exact: true }).waitFor();
    await button('邀请 AI 讨论').click();
    await page.getByTestId('thought-input').fill('@AI 灯光还有什么含义');
    await button('发送想法').click();
    await page.getByText('楼内回声', { exact: true }).waitFor();
    await snap('discussion');
    const notes = (await state()).notes;
    assert.equal(notes.length, 3);
    assert(notes.every((n) => n.isThought && n.thoughtId && !n.hasConflict));
    assert.equal(new Set(notes.map((n) => n.thoughtId)).size, 3);
    const ai = notes.find((n) => n.isAiThought);
    assert.equal(ai.replyTo, notes.find((n) => n.readerNote.startsWith('@AI')).thoughtId);
    assert(notes.every((n) => n.bookKey === key && n.content === quote && n.cfi === anchor));
    await button('关闭想法面板').click();
    await select('问 AI');
    await ask('灯光为何还在？', '第一种解释');
    await preview();
    await ask('能再说说吗？', '第二种解释');
    await page.locator('summary[aria-label=回答操作]').last().press('Enter');
    await button('重新生成').last().click();
    await answered('另一条分支');
    await wait(async () => (await state()).sessions[0]?.messages.length === 5, 'second branch');
    const chat = (await state()).sessions[0];
    assert.equal(chat.bookKey, key);
    assert.deepEqual(chat.leaves, [3, 4]);
    assert.equal(chat.messages[1].citations[0].excerpt, quote);
    assert.equal(chat.messages[1].citations[0].bookKey, key);
    await snap('branches');
    console.log(
      'PASS explicit AI in the right thread, citation preview without position change, follow-up, and regenerated sibling',
    );
  } else {
    await visible('风从北岸吹来，小船已经到家。');
    assert.equal(initial.notes.length, 3);
    assert(initial.notes.some((n) => n.readerNote === '离线重开后，我仍记得这盏灯。'));
    assert.equal(initial.sessions.length, 1);
    const chat = initial.sessions[0];
    assert.equal(chat.bookKey, key);
    assert.deepEqual(chat.customTags, ['离线核对']);
    await snap('pc-chapter');
    await page.getByTitle('书内 AI 对话', { exact: true }).click();
    const selector = page.getByLabel('本书对话', { exact: true });
    await wait(async () => await selector.isEnabled(), 'restored history');
    await selector.selectOption(chat.id);
    const menu = page.locator('summary[aria-label="会话菜单"]');
    await menu.click();
    const branches = page.getByLabel('对话分支', { exact: true });
    const old = chat.messages.findIndex((m) => m.content.includes('第二种解释'));
    const other = chat.messages.findIndex((m) => m.content.includes('另一条分支'));
    assert.equal(chat.leaves.length, 2);
    await branches.selectOption(String(other));
    await answered('另一条分支');
    await branches.selectOption(String(old));
    await answered('第二种解释');
    // The branch picker now lives in a menu over the transcript. Dismiss
    // it like a reader before opening an earlier citation underneath.
    await menu.click();
    await branches.waitFor({ state: 'hidden' });
    await preview();
    await ask('接着原来的回答往下说。', '从原分支追问完成');
    const final = await state();
    // Laying out the final short chapter and previewing chapter 3 are not
    // turns. The cloud must still hold the desktop's exact reading anchor.
    assert.equal(final.book.lastReadPosition, initial.book.lastReadPosition);
    assert.equal(final.book.readingPercentage, initial.book.readingPercentage);
    const result = final.sessions[0];
    assert.equal(result.messages.length, 7);
    assert.deepEqual(result.leaves, [other, 6]);
    // The codec elides a parent when the preceding array item is already it.
    const parent = (i) => result.messages[i].parent ?? i - 1;
    assert.equal(parent(5), old);
    assert.equal(parent(6), 5);
    await snap('continued');
    console.log(
      'PASS fresh browser resumed chapter 4, PC edits and tag, reopened both branches, previewed source and continued the original only',
    );
  }
  assert(!(await page.locator('body').innerText()).includes('INTERNAL_FIXTURE'));
  assert.deepEqual(errors, []);
} catch (error) {
  if (page && !page.isClosed()) {
    await snap('error').catch(() => {});
    console.error(
      (
        await page
          .locator('body')
          .innerText()
          .catch(() => '')
      ).slice(-1800),
    );
  }
  throw error;
} finally {
  await browser?.close();
  await vite?.close();
  await rm(dir, { recursive: true, force: true });
}

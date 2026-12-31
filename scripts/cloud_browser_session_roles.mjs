// Launched by server/test/personal_memory_test.dart with its isolated hub.
import assert from 'node:assert/strict';
import path from 'node:path';
import fs from 'node:fs/promises';
import os from 'node:os';
import { fileURLToPath } from 'node:url';
import { createServer } from '../web_client/node_modules/vite/dist/node/index.js';

const root = fileURLToPath(new URL('../web_client/', import.meta.url));
const { chromium, webkit } = await import(process.env.PLAYWRIGHT);
const target = process.env.MEMORY_TEST_ORIGIN;
assert.match(target, /^http:\/\/127\.0\.0\.1:\d+$/);
assert.ok(process.env.MEMORY_TEST_SESSION);
const cacheDir = await fs.mkdtemp(path.join(os.tmpdir(), 'anx-role-'));
const html = `<!doctype html><html lang="zh-CN"><head><meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1"></head>
<body><main id="root" style="height:100dvh"></main><script type="module">
import {createElement as h} from 'react';
import {createRoot} from 'react-dom/client';
import {MemoryRouter} from 'react-router-dom';
import {QueryClient,QueryClientProvider} from '@tanstack/react-query';
import {AiPage} from '/src/pages/AiPage.tsx';
import {AutomaticMemory} from '/src/components/PersonalMemory.tsx';
import {InBookAiPanel} from '/src/reader/InBookAiPanel.tsx';
import {api} from '/src/api/client.ts';
import {openWebState} from '/src/api/webStateApi.ts';
import '/src/index.css';
await openWebState(await api.me());
window.fixtureApi = api;
const params=new URLSearchParams(location.search);
const bookKey=params.get('book');
const panel = params.has('settings') ? h(AutomaticMemory,{expanded:true}) : bookKey ? h(InBookAiPanel,{bookKey,bookTitle:'合成资料',chapterTitle:'第一章',getChapterText:async()=>'',onJumpToLocator(){},onClose(){}}) : h(AiPage);
const router=h(MemoryRouter,{initialEntries:['/ai'+location.search]},panel);
createRoot(document.querySelector('#root')).render(h(QueryClientProvider,{client:new QueryClient()},router));
</script></body></html>`;
let browser, vite, page;
try {
  vite = await createServer({
    root,
    cacheDir,
    logLevel: 'error',
    optimizeDeps: { entries: ['src/pages/AiPage.tsx', 'src/reader/InBookAiPanel.tsx'] },
    server: {
      host: '127.0.0.1',
      port: 0,
      hmr: false,
      watch: null,
      proxy: { '/api': { target } },
    },
    plugins: [
      {
        name: 'synthetic-reader',
        configureServer(server) {
          server.middlewares.use(async (req, res, next) => {
            if (req.url?.split('?')[0] !== '/test-role.html') return next();
            res.setHeader('content-type', 'text/html');
            res.end(await server.transformIndexHtml('/test-role.html', html));
          });
        },
      },
    ],
  });
  await vite.listen();
  const url = vite.resolvedUrls.local[0] + 'test-role.html';
  browser = process.env.WEBKIT
    ? await webkit.launch({ executablePath: process.env.WEBKIT })
    : await chromium.launch({
        executablePath: process.env.CHROME,
        args: [
          '--no-sandbox',
          '--disable-background-networking',
          '--host-resolver-rules=MAP * ~NOTFOUND, EXCLUDE 127.0.0.1',
        ],
      });
  console.log('Browser', browser.version());
  page = await browser.newPage({ viewport: { width: 390, height: 820 }, serviceWorkers: 'block' });
  page.setDefaultTimeout(10500);
  const errors = [];
  page.on('pageerror', (err) => errors.push(err.message));
  await page.context().addCookies([{
    name: 'anx_session', value: process.env.MEMORY_TEST_SESSION, httpOnly: true, url: new URL(url).origin + '/',
  }]);
  await page.route('**/*', (route) => {
    const loc = new URL(route.request().url());
    if (loc.origin !== new URL(url).origin) {
      errors.push('external request');
      return route.abort();
    }
    return route.continue();
  });
  await page.goto(url + '?settings');
  await page.getByLabel('开启记忆').check();
  await page.getByRole('button', { name: '保存记忆设置' }).click();
  await page.getByText('已保存记忆设置').waitFor();
  assert.equal(await page.getByText(/0 条记忆|查看生效记忆（0 条）/).count(), 0);
  await page.goto(url);
  const role = page.locator('select[aria-label="伴读角色"]');
  const parameters = page.locator('summary[aria-label="对话参数"]');
  const openParameters = async () => {
    if (!await role.isVisible()) await parameters.click();
  };
  await role.waitFor({ state: 'attached' });
  const key = await page.evaluate(async () => {
    const api = window.fixtureApi;
    for (const [id, text] of [
      ['1', 'selected-global'],
      ['2', 'selected-book'],
      ['3', 'unrelated-memory'],
    ]) {
      await api.upsertReadingData('memories', id, { text, tags: [] });
    }
    for (const id of ['global', 'book'])
      await api.upsertReadingData('roles', 'custom-' + id, {
        name: '会话角色 ' + id,
        body: 'Read carefully ' + id,
      });
    return (
      await api.importBookFile(new File(['第一章 旅程\n去河边看彩虹。'], 'role.txt', { type: 'text/plain' }))
    ).bookKey;
  });
  const sessions = () => page.evaluate(async () => (await window.fixtureApi.listAiSessions()).sessions);
  const saveRole = async (id, value) => {
    const ack = page.waitForResponse(
      (r) => r.request().method() === 'PUT' && r.url().endsWith('/api/ai/sessions/' + id),
    );
    await openParameters();
    await role.selectOption(value);
    const response = await ack;
    assert.equal(response.status(), 200);
    const saved = (await response.json()).session;
    assert.equal(saved.roleId, value);
    assert.equal(saved.messages.length, 2);
    assert(!JSON.stringify(saved).includes('unsubmitted-draft'));
    await page.waitForFunction(
      (value) =>
        [...document.querySelectorAll('select')].some(
          (s) => s.getAttribute('aria-label') === '伴读角色' && !s.disabled && s.value === value,
        ),
      value,
    );
  };
  const entry = page.getByText('已附带 3 条记忆', { exact: true });
  const snap = async (label) => {
    if (process.env.EVIDENCE)
      await page.screenshot({ path: path.join(process.env.EVIDENCE, label + '.png') });
  };
  for (const [index, kind] of ['global', 'book'].entries()) {
    const book = kind === 'book';
    await page.goto(url + (book ? '?book=' + encodeURIComponent(key) : ''));
    const input = page.getByTestId(book ? 'inbook-ai-input' : 'ai-chat-input');
    const send = page.getByTestId(book ? 'inbook-ai-send-btn' : 'ai-chat-send-btn');
    const custom = 'custom-' + kind;
    await openParameters();
    await role.selectOption(custom);
    assert.equal((await sessions()).length, index);
    assert.equal(await entry.count(), 0);
    await parameters.click();
    const memory = page.getByRole('checkbox', { name: '记忆', exact: true });
    assert.equal(await memory.count(), 0);
    assert.equal(await page.getByText(/本轮将附带|查看生效记忆/).count(), 0);
    await input.fill('Question ' + kind);
    await send.click();
    await entry.waitFor();
    const session = (await sessions()).find((s) => (book ? s.bookKey === key : !s.bookKey));
    assert.equal(session.roleId, custom);
    assert.equal(session.messages.length, 2);
    assert.equal(session.messages.at(-1).memoryCount, 3);
    assert(!JSON.stringify(session.messages).includes('unrelated-memory'));
    await input.fill('unsubmitted-draft');
    await saveRole(session.id, 'scholar');
    assert.equal(await input.inputValue(), 'unsubmitted-draft');
    await page.reload();
    await entry.waitFor();
    assert.equal(await memory.count(), 0);
    await snap('memory-' + kind);
    assert.equal(await role.inputValue(), 'scholar');
    assert.equal(await input.inputValue(), 'unsubmitted-draft');
    console.log(
      'PASS',
      kind,
      'no placeholder, actual streamed answer, one library memory setting and a saved reply count, immediate role save and draft after reload',
    );
    await saveRole(session.id, custom);
    await page.evaluate(async (id) => {
      const api = window.fixtureApi;
      const item = (await api.listReadingData('roles')).items.find((r) => r.id === id);
      await api.deleteReadingData('roles', id, item.revision);
    }, custom);
    if (await role.isVisible()) await parameters.click();
    await send.click();
    await openParameters();
    await page.getByRole('alert').filter({ hasText: /^原角色不可用，请重选$/ }).waitFor();
    assert(await send.isDisabled());
    assert.equal((await sessions()).find((s) => s.id === session.id).messages.length, 2);
    assert.equal(await input.inputValue(), 'unsubmitted-draft');
    await snap('missing-' + kind);
    await saveRole(session.id, '');
    assert(await send.isEnabled());
    if (book) {
      const choice = page.getByLabel('本书对话');
      await choice.selectOption('');
      await entry.waitFor({ state: 'detached' });
      await openParameters();
      await role.selectOption('critical');
      assert.equal((await sessions()).length, 2);
      await choice.selectOption(session.id);
      await entry.waitFor();
      assert.equal(await role.inputValue(), '');
    }
    console.log(
      'PASS',
      kind,
      'deleted role preflight blocks the write, explicitly restoring default persists',
    );
  }
  assert.deepEqual(errors, []);
} catch (e) {
  console.error(
    (
      await page
        ?.locator('body')
        .innerText()
        .catch(() => '')
    )?.slice(-1400),
  );
  throw e;
} finally {
  await browser?.close();
  await vite?.close();
  await fs.rm(cacheDir, { recursive: true, force: true });
}

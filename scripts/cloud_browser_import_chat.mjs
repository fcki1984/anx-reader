// Launched only by server/test/import_chat_test.dart with its isolated hub.
import assert from 'node:assert/strict';
import path from 'node:path';
import fs from 'node:fs/promises';
import os from 'node:os';
import { fileURLToPath } from 'node:url';
const root = fileURLToPath(new URL('../web_client/', import.meta.url));
const { createServer } = await import(path.join(root, 'node_modules/vite/dist/node/index.js'));
const { chromium, webkit } = await import(process.env.PLAYWRIGHT || 'playwright-core');
const engine = process.env.WEBKIT ? webkit : chromium;
const target = process.env.IMPORT_CHAT_ORIGIN;
assert.match(target, /^http:\/\/127\.0\.0\.1:\d+$/);
assert.ok(process.env.IMPORT_CHAT_SESSION);
const cacheDir = await fs.mkdtemp(path.join(os.tmpdir(), 'anx-import-chat-'));
const html = `<!doctype html><html lang="zh-CN"><head><meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1"></head>
<body><main id="root" style="height:100dvh"></main><script type="module">
import React from 'react';
import {createRoot} from 'react-dom/client';
import {MemoryRouter} from 'react-router-dom';
import {QueryClient,QueryClientProvider} from '@tanstack/react-query';
import {AiPage} from '/src/pages/AiPage.tsx';

import {InBookAiPanel} from '/src/reader/InBookAiPanel.tsx';
import {api} from '/src/api/client.ts';
import '/src/index.css';
import {openWebState} from '/src/api/webStateApi.ts';
await openWebState(await api.me());
const h=React.createElement;
const panel = location.search==='?book' ? h(InBookAiPanel,{
  bookKey:(await api.listBooks()).books[0].bookKey,bookTitle:'合成读本',currentCfi:'pos',chapterTitle:'第一章',
  getChapterText:async()=>'',onClose:()=>{},onJumpToLocator:()=>{}
}) : h(AiPage);
const router=h(MemoryRouter,{initialEntries:['/ai'+location.search]},panel);
createRoot(document.querySelector('#root')).render(h(QueryClientProvider,{client:new QueryClient()},router));
</script></body></html>`;
let browser, vite;
try {
  vite = await createServer({
    root,
    cacheDir,
    optimizeDeps: { entries: ['src/pages/AiPage.tsx'] },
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
            if (req.url?.split('?')[0] !== '/test-import-chat.html') return next();
            res.setHeader('content-type', 'text/html');
            res.end(await server.transformIndexHtml('/test-import-chat.html', html));
          });
        },
      },
    ],
    logLevel: 'error',
  });
  await vite.listen();
  const url = vite.resolvedUrls.local[0] + 'test-import-chat.html';
  browser = await engine.launch({
    executablePath: process.env.WEBKIT || process.env.CHROME,
    args:
      engine === chromium
        ? [
            '--no-sandbox',
            '--disable-background-networking',
            '--host-resolver-rules=MAP * ~NOTFOUND, EXCLUDE 127.0.0.1',
          ]
        : [],
  });
  console.log(engine.name(), browser.version());
  const ctx = await browser.newContext({ viewport: { width: 390, height: 800 }, serviceWorkers: 'block' });
  await ctx.addCookies([{
    name: 'anx_session', value: process.env.IMPORT_CHAT_SESSION, httpOnly: true, url: new URL(url).origin + '/',
  }]);
  const errors = [];
  await ctx.route('**/*', (route) => {
    const loc = new URL(route.request().url());
    if (loc.origin !== new URL(url).origin) {
      errors.push(loc.pathname);
      return route.abort();
    }
    return route.continue();
  });
  const page = await ctx.newPage();
  page.on('response', async (r) => {
    if (!r.ok()) console.log(r.status(), new URL(r.url()).pathname);
  });
  page.setDefaultTimeout(9500);
  page.on('pageerror', (err) => {
    errors.push(err.message);
    console.error(err.message);
  });

  const streams = [];
  page.on('request', (req) => {
    if (req.url().endsWith('/api/ai/chat/stream')) streams.push(req.postDataJSON());
  });
  const openActions = () => page.locator('summary[aria-label=回答操作]').last().press('Enter');
  const button = page.getByRole('button', { name: '重新生成', exact: true });
  const input = page.getByTestId('ai-chat-input');
  const book = page.getByLabel('本书对话');
  const capture = async (name) => {
    if (process.env.EVIDENCE) await page.screenshot({ path: path.join(process.env.EVIDENCE, name + '.png') });
  };
  await page.goto(url + '?session=live');
  await page.getByText('写下的前半句', { exact: true }).first().waitFor();
  await openActions();
  await button.waitFor();
  assert(await input.isDisabled());
  assert(await button.isDisabled());
  await page.goto(url + '?session=placeholder');
  await page.getByText('生成中断', { exact: true }).waitFor();
  assert.equal(await page.getByText(/已保留部分回复/).count(), 0);
  await openActions();
  assert(await button.isEnabled());
  await page.goto(url + '?book');
  await book.selectOption('unfinished');
  await page.getByText('生成中断 · 已保留部分回复', { exact: true }).waitFor();
  await book.selectOption('placeholder');
  await page.getByText('生成中断', { exact: true }).waitFor();
  assert.equal(await page.getByText(/已保留部分回复/).count(), 0);
  await capture('book-placeholder');
  assert.equal(streams.length, 0);
  console.log('PASS live checkpoint disabled, no auto-call on open or switch, empty and partial labels');
  await openActions();
  await button.click();
  await page.getByText('fixture reply 1', { exact: true }).first().waitFor();
  assert.equal(streams.length, 1);
  assert.equal(streams[0].retryMessageId, 'placeholder_11');
  await capture('book-retry');
  await page.goto(url + '?session=unfinished');
  await page.getByText('生成中断 · 已保留部分回复', { exact: true }).waitFor();
  await input.fill('新的追问');
  await capture('global-partial');
  assert.equal(streams.length, 1);
  await page.getByTestId('ai-chat-send-btn').click();
  await page.getByText('fixture reply 2', { exact: true }).first().waitFor();
  assert.equal(streams.length, 2);
  assert.equal(streams[1].sessionId, 'unfinished');
  await capture('global-followup');
  assert.deepEqual(errors, []);
  console.log('PASS book explicit retry by answer id, global explicit follow-up, two streams');
} catch (error) {
  const page = browser?.contexts()[0]?.pages()[0];
  if (page) console.error((await page.locator('body').innerText()).slice(-800));
  throw error;
} finally {
  await browser?.close();
  await vite?.close();
  await fs.rm(cacheDir, { recursive: true, force: true });
}

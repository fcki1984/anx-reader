// Launched only by server/test/chat_compaction_test.dart with its isolated hub.
import assert from 'node:assert/strict';
import path from 'node:path';
import fs from 'node:fs/promises';
import os from 'node:os';
import { fileURLToPath } from 'node:url';
const root = fileURLToPath(new URL('../web_client/', import.meta.url));
const { createServer } = await import(path.join(root, 'node_modules/vite/dist/node/index.js'));
const { chromium, webkit } = await import(process.env.PLAYWRIGHT);
const engine = process.env.WEBKIT ? webkit : chromium;
const target = process.env.COMPACT_TEST_ORIGIN;
assert.match(target, /^http:\/\/127\.0\.0\.1:\d+$/);
assert.ok(process.env.COMPACT_TEST_AUTH);
const cacheDir = await fs.mkdtemp(path.join(os.tmpdir(), 'anx-compact-'));
const html = `<!doctype html><html lang="zh-CN"><head><meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1"></head>
<body><main id="root" style="height:100dvh"></main><script type="module">
import React from 'react';
import {createRoot} from 'react-dom/client';
import {MemoryRouter} from 'react-router-dom';
import {QueryClient,QueryClientProvider} from '@tanstack/react-query';
import {AiPage} from '/src/pages/AiPage.tsx';
import {CompressionSettings} from '/src/components/CompressionSettings.tsx';
import {InBookAiPanel} from '/src/reader/InBookAiPanel.tsx';
import {api} from '/src/api/client.ts';
import '/src/index.css';
await api.me();
const h=React.createElement;
const panel = location.search==='?settings' ? h(CompressionSettings) : location.search==='?book' ? h(InBookAiPanel,{
  bookKey:(await api.listBooks()).books[0].bookKey,bookTitle:'合成读本',currentCfi:'pos',chapterTitle:'第一章',
  getChapterText:async()=>'',onClose:()=>{},onJumpToLocator:()=>{}
}) : h(AiPage);
const router=h(MemoryRouter,{initialEntries:['/ai?session=global']},panel);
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
      proxy: { '/api': { target, headers: { authorization: process.env.COMPACT_TEST_AUTH } } },
    },
    plugins: [
      {
        name: 'synthetic-reader',
        configureServer(server) {
          server.middlewares.use(async (req, res, next) => {
            if (req.url?.split('?')[0] !== '/test-compact.html') return next();
            res.setHeader('content-type', 'text/html');
            res.end(await server.transformIndexHtml('/test-compact.html', html));
          });
        },
      },
    ],
    logLevel: 'error',
  });
  await vite.listen();
  const url = vite.resolvedUrls.local[0] + 'test-compact.html';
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

  await page.goto(url + '?settings');
  await page.locator('summary').click();
  const enabled = page.getByLabel('自动压缩长对话');
  const recall = page.getByLabel('按关键词回忆已压缩的对话');
  assert.equal(await enabled.isChecked(), false);
  assert.equal(await recall.isChecked(), false);
  await enabled.check();
  await recall.check();
  await page.getByLabel('压缩模型').selectOption({ label: 'fixture · compact' });
  await page.getByLabel('同时后台压缩的会话数').fill('2');
  await page.getByLabel('至少保留最近轮数').fill('1');
  await page.getByLabel('缩小批次重试次数').fill('0');
  await page.getByLabel('压缩后目标').fill('80');
  await page.getByRole('button', { name: '保存压缩设置' }).click();
  await page.getByText('已保存', { exact: true }).waitFor();
  await page.reload();
  await page.locator('summary').click();
  assert.equal(await page.getByLabel('同时后台压缩的会话数').inputValue(), '2');
  assert.equal(await recall.isChecked(), true);
  for (const entry of ['global', 'book']) {
    await page.goto(url + '?' + entry);
    await page.getByText('archive4', { exact: true }).first().waitFor();
    const draft = page.locator('textarea:visible').first();
    const submit = async (text) => {
      await draft.fill(text);
      await draft.evaluate((el) => el.form.requestSubmit());
    };
    let release;
    const pause = new Promise((resolve) => {
      release = resolve;
    });
    const post = [];
    const route = async (r) => {
      const body = r.request().postDataJSON();
      post.push(body);
      if (post.length === 1) {
        await pause;
        await r.fulfill({ status: 502, json: { message: 'simulated outage' } });
      } else await r.continue();
    };
    await page.route('**/api/ai/compress', route);
    await submit('first followup');
    await page
      .getByText('new answer', { exact: true })
      .first()
      .waitFor()
      .catch(async (e) => {
        console.log((await page.locator('body').innerText()).slice(-400));
        throw e;
      });
    assert.equal(await draft.inputValue(), '');
    await draft.fill('second followup');
    const failed = page.waitForResponse((r) => r.url().endsWith('/api/ai/compress') && r.status() === 502);
    release();
    await failed;
    assert.equal(await draft.inputValue(), 'second followup');
    const completed = page.waitForResponse((r) => r.url().endsWith('/api/ai/compress') && r.ok());
    await submit('second followup');
    const response = await completed;
    assert.equal((await response.json()).summary, 'saved summary');
    await page.getByText('new answer', { exact: true }).nth(1).waitFor();
    const write = page.waitForRequest(
      (r) => r.method() === 'PUT' && r.url().endsWith('/api/ai/sessions/' + entry),
    );
    await submit('localkeyword last followup');
    const saved = (await write).postDataJSON();
    assert.equal(saved.contextSummary.text, 'saved summary');
    assert.equal(saved.messages.length, 15);
    assert.equal(saved.messages[1].content, 'archive0');
    await page.getByText('new answer', { exact: true }).nth(2).waitFor();
    await page.getByText('本轮回忆了 3 轮早期对话', { exact: true }).click();
    const recalled = page.locator('details').filter({ hasText: '本轮回忆了' });
    await recalled.getByText('archive4', { exact: true }).waitFor();
    assert.equal(await recalled.getByText('archive0', { exact: true }).count(), 0);
    assert.equal(await page.evaluate(() => document.documentElement.scrollWidth > innerWidth), false);
    assert.equal(post[0].settings.concurrency, 2);
    assert.equal(post[1].sessionId, entry);
    assert.ok(post.every((body) => !body.messages && body.automatic));
    if (process.env.EVIDENCE)
      await page.screenshot({ path: path.join(process.env.EVIDENCE, entry + '.png') });
    await page.unroute('**/api/ai/compress', route);
    console.log(
      'PASS',
      entry,
      'saved reply while pending, failed task preserves draft, later retry, next-turn checkpoint, three ranked original pairs',
    );
  }
  assert.deepEqual(errors, []);
} finally {
  await browser?.close();
  await vite?.close();
  await fs.rm(cacheDir, { recursive: true, force: true });
}

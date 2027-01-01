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
assert.ok(process.env.COMPACT_TEST_SESSION);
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
import {api,libraryUrl} from '/src/api/client.ts';
import {openWebState,refreshWebState} from '/src/api/webStateApi.ts';
import '/src/index.css';
await openWebState(await api.me());
const events = new EventSource(libraryUrl('/api/events'));
events.addEventListener('web-state', () => void refreshWebState());
window.addEventListener('pagehide', () => events.close());
const h=React.createElement;
const panel = location.search==='?settings' ? h(CompressionSettings) : location.search==='?book' ? h(InBookAiPanel,{
  bookKey:(await api.listBooks()).books[0].bookKey,bookTitle:'合成读本',currentCfi:'pos',chapterTitle:'第一章',
  initialSession:'book',
  getChapterText:async()=>'',onClose:()=>{},onJumpToLocator:()=>{}
}) : h(AiPage);
const router=h(MemoryRouter,{initialEntries:[location.search==='?split'?'/ai?session=split':'/ai?session=global']},panel);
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
  await ctx.addCookies([{
    name: 'anx_session', value: process.env.COMPACT_TEST_SESSION, httpOnly: true, url: new URL(url).origin + '/',
  }]);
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
  await page.getByText('会话压缩', { exact: true }).click();
  const enabled = page.getByLabel('自动压缩长对话');
  const recall = page.getByLabel('按关键词回忆已压缩的对话');
  assert.equal(await enabled.isChecked(), false);
  assert.equal(await recall.isChecked(), false);
  await enabled.check();
  await recall.check();
  await page.getByLabel('压缩模型').selectOption({ label: '跟随默认 · compact' });
  await page.getByText('压缩规则与高级设置', { exact: true }).click();
  await page.getByLabel('同时后台压缩的会话数').fill('2');
  await page.getByLabel('尽量保留最近轮数').fill('1');
  await page.getByLabel('缩小批次重试次数').fill('0');
  await page.getByLabel('压缩后目标').fill('80');
  await page.getByRole('button', { name: '保存压缩设置' }).click();
  await page.getByText('已保存', { exact: true }).waitFor();
  await page.reload();
  await page.getByText('会话压缩', { exact: true }).click();
  await page.getByText('压缩规则与高级设置', { exact: true }).click();
  assert.equal(await page.getByLabel('同时后台压缩的会话数').inputValue(), '2');
  assert.equal(await recall.isChecked(), true);
  for (const entry of ['global', 'book']) {
    await page.goto(url + '?' + entry);
    await page.getByText('archive4', { exact: true }).first().waitFor();
    // The seeded legacy transcript has no route. Choose the main model
    // explicitly in this two-model library, leaving compact for summaries.
    await page.getByTestId('chat-model-select').selectOption(JSON.stringify(['fixture', 'main']));
    const dialog = (tab) => tab.getByRole('dialog', { name: '会话压缩' });
    const open = async (tab) => {
      if (!await tab.getByRole('button', { name: '压缩上下文', exact: true }).isVisible())
        await tab.locator('summary[aria-label="会话菜单"]').click();
      await tab.getByRole('button', { name: '压缩上下文', exact: true }).click();
      const panel = dialog(tab);
      await panel.getByText('压缩模型 · compact', { exact: true }).waitFor();
      await panel.getByText('会话预算 · 4096 tokens', { exact: true }).waitFor();
      return panel;
    };
    const action = (panel, name) => panel.getByRole('button', { name, exact: true }).click();
    const pauseBox = (tab) => dialog(tab).getByLabel('暂停本会话自动压缩');
    const preview = (tab) => dialog(tab).getByText('自动摘要 · 待下一问采用', { exact: true });
    const draft = page.locator('textarea:visible').first();
    const submit = async (text) => {
      await draft.fill(text);
      await draft.evaluate((el) => el.form.requestSubmit());
    };
    const post = [];
    const route = async (r) => {
      post.push(r.request().postDataJSON());
      await r.continue();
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
    const failedPanel = await open(page);
    await failedPanel.getByText('回答结束后 · 压缩未完成', { exact: true }).waitFor();
    await action(failedPanel, '关闭');
    assert.equal(await draft.inputValue(), 'second followup');
    await submit('second followup');
    await page.getByText('new answer', { exact: true }).nth(1).waitFor();
    const panel = await open(page);
    // The failed background run was retried before this question. Only
    // the short protected reply remains, so no second preview is needed.
    await panel.getByText(/提问前 · 已采用摘要/).waitFor();
    await panel.getByText(/整窗估算.*压缩前.*压缩后/).waitFor();
    await panel.getByText(/摘要用量.*输入 3530.*输出 2.*缓存命中 未提供/).waitFor();
    await panel.getByText(/已保存的摘要 · 覆盖前/).waitFor();
    assert.equal(await preview(page).count(), 0);
    assert.equal(await pauseBox(page).isChecked(), false);
    assert.equal(post.length, 0, 'a managed reply must not send a second browser compression');
    await action(panel, '关闭');
    const write = page.waitForRequest(
      (r) => r.method() === 'POST' && r.url().endsWith('/api/ai/chat/stream') && r.postDataJSON().sessionId === entry,
    );
    await submit('localkeyword last followup');
    const saved = (await write).postDataJSON().sessionWrite;
    assert.equal(saved.contextSummary.text, 'saved summary');
    assert.equal(saved.messages.length, 15);
    assert.equal(saved.messages[1].content, 'archive0');
    await page.getByText('new answer', { exact: true }).nth(2).waitFor();
    const recallLabel = page.getByText(/^本轮回忆了 \d+ 轮早期对话$/);
    await recallLabel.waitFor().catch(async (err) => {
      console.error(entry, 'no recalled turns', await page.evaluate(async () => {
        const { cloudState } = await import('/src/api/cloudState.ts');
        const { libraryStorageKey } = await import('/src/api/client.ts');
        return cloudState.getItem(libraryStorageKey('autoCompact-result-v1.' +
          (location.search === '?book' ? 'book' : 'global')));
      }));
      throw err;
    });
    const recallTitle = await recallLabel.textContent();
    assert.equal(recallTitle, '本轮回忆了 6 轮早期对话');
    console.log(entry, 'recalled', recallTitle, 'tip', saved.contextSummary.throughId);
    await recallLabel.click();
    const recalled = page.locator('details').filter({ hasText: '本轮回忆了' });
    await recalled.getByText('archive4', { exact: true }).waitFor();
    const excerpts = await recalled.locator('strong + p').evaluateAll(nodes =>
      nodes.map(n => n.innerText).filter(t => t.startsWith('archive')));
    console.log(entry, 'ranked excerpts', excerpts.join(','));
    assert.deepEqual(excerpts, ['archive4', 'archive3', 'archive2', 'archive1', 'archive0']);
    await recalled.getByText('first followup', { exact: true }).waitFor();
    assert.equal(await recalled.getByText('second followup', { exact: true }).count(), 0);
    assert.equal(await page.evaluate(() => document.documentElement.scrollWidth > innerWidth), false);
    assert.equal(post.length, 0);
    if (process.env.EVIDENCE)
      await page.screenshot({ path: path.join(process.env.EVIDENCE, entry + '.png') });
    await page.unroute('**/api/ai/compress', route);
    console.log(
      'PASS',
      entry,
      'saved reply while pending, failed task preserves draft, later retry, next-turn checkpoint, all five ranked original pairs',
    );
    await draft.fill(entry + ' keep my draft');
    await open(page);
    await preview(page).waitFor().catch(async (err) => {
      console.error(entry, (await panel.innerText()).slice(0, 900));
      throw err;
    });
    await panel.getByText(/已保存的摘要 · 覆盖前/).waitFor();
    await panel.getByText(recallTitle, { exact: true }).click();
    await panel.getByText('archive4', { exact: true }).waitFor();
    if (process.env.EVIDENCE)
      await page.screenshot({ path: path.join(process.env.EVIDENCE, entry + '-panel.png') });
    const peer = await ctx.newPage();
    peer.setDefaultTimeout(9500);
    await peer.goto(url + '?' + entry);
    await open(peer);
    await pauseBox(peer).check();
    await panel.getByText('本会话已暂停自动压缩', { exact: true }).waitFor();
    await preview(page).waitFor({ state: 'detached' });
    assert.equal(await pauseBox(page).isChecked(), true);
    await peer.reload();
    await open(peer);
    assert.equal(await pauseBox(peer).isChecked(), true);
    await peer.close();
    const manual = [];
    let fail = true;
    const inspect = async (r) => {
      const body = r.request().postDataJSON();
      manual.push(body);
      if (fail) await r.fulfill({ status: 502, json: { message: 'mock rebuild failed' } });
      else await r.continue();
    };
    await page.route('**/api/ai/compress', inspect);
    await action(panel, '从原文重新生成');
    await panel.getByRole('alert').waitFor();
    await panel.getByText('saved summary', { exact: true }).waitFor();
    fail = false;
    await action(panel, '从原文重新生成');
    await panel.waitFor({ state: 'detached' });
    await page.getByText(/已压缩当前分支的对话.*整窗估算由 \d+ 变为 \d+ tokens/).waitFor();
    await page.getByText(/已压缩当前分支的对话.*摘要用量.*输入 3750.*输出 2.*缓存命中 未提供/).waitFor();
    assert.equal(manual.length, 2);
    assert.ok(manual.every((b) => b.rebuild && !b.automatic && Number.isInteger(b.configRevision)));
    assert.equal(await draft.inputValue(), entry + ' keep my draft');
    await open(page);
    await action(panel, '清除摘要');
    await action(panel, '确认清除');
    await panel.waitFor({ state: 'detached' });
    assert.equal(await draft.inputValue(), entry + ' keep my draft');
    await open(page);
    await panel.getByText('当前分支尚未保存摘要。', { exact: true }).waitFor();
    await action(panel, '关闭');
    const next = page.waitForRequest(
      (r) => r.method() === 'POST' && r.url().endsWith('/api/ai/chat/stream') && r.postDataJSON().sessionId === entry,
    );
    await submit('after clear ' + entry);
    assert.ok(!(await next).postDataJSON().sessionWrite.contextSummary);
    await page.getByText('new answer', { exact: true }).nth(3).waitFor();
    await open(page);
    assert.equal(await pauseBox(page).isChecked(), true);
    assert.equal(manual.length, 2);
    await action(panel, '关闭');
    await page.unroute('**/api/ai/compress', inspect);
    console.log(
      'PASS',
      entry,
      'open without charge, measured automatic and manual summary usage, pause across tabs and reload, discard preview, failed and successful rebuild, clear, draft and raw next question',
    );
  }
  await page.goto(url + '?split');
  const branch = page.getByLabel('对话分支');
  await page.locator('summary[aria-label="会话菜单"]').click();
  await branch.waitFor();
  assert.equal(await branch.inputValue(), '10');
  const show = async () => {
    if (!await branch.isVisible()) await page.locator('summary[aria-label="会话菜单"]').click();
    await page.getByRole('button', { name: '压缩上下文', exact: true }).click();
  };
  const panel = page.getByRole('dialog', { name: '会话压缩' });
  const choose = (name) => panel.getByRole('button', { name, exact: true }).click();
  await show();
  await panel.getByText('已有摘要不适用于当前分支，本次不会使用。', { exact: true }).waitFor();
  assert.equal(await panel.getByText('split answer only', { exact: true }).count(), 0);
  assert.equal(await panel.getByRole('button', { name: '清除摘要' }).count(), 0);
  await choose('关闭');
  if (!await branch.isVisible()) await page.locator('summary[aria-label="会话菜单"]').click();
  await branch.selectOption('9');
  const draft = page.getByTestId('ai-chat-input');
  await draft.fill('keep this branch draft');
  await show();
  await panel.getByText('split answer only', { exact: true }).waitFor();
  await choose('清除摘要');
  await choose('确认清除');
  await panel.waitFor({ state: 'detached' });
  assert.equal(await branch.inputValue(), '9');
  assert.equal(await draft.inputValue(), 'keep this branch draft');
  await show();
  await panel.getByText('当前分支尚未保存摘要。', { exact: true }).waitFor();
  let releaseManual;
  const delayed = new Promise((resolve) => {
    releaseManual = resolve;
  });
  let attemptedWrite = false;
  page.on('request', (r) => {
    if (r.method() === 'PUT' && r.url().endsWith('/api/ai/sessions/split')) attemptedWrite = true;
  });
  await page.route('**/api/ai/compress', async (route) => {
    await delayed;
    await route
      .fulfill({ status: 200, json: { ok: true, throughId: 'a3', summary: 'late response' } })
      .catch(() => {});
  });
  const pending = page.waitForRequest((r) => r.url().endsWith('/api/ai/compress'));
  await choose('立即压缩');
  assert.equal((await pending).postDataJSON().tip, 9);
  await page.goto(url + '?book');
  releaseManual();
  await page.getByText('after clear book', { exact: true }).first().waitFor();
  assert.equal(attemptedWrite, false);
  assert.equal(await page.getByText('late response', { exact: true }).count(), 0);
  console.log(
    'PASS sibling hides unrelated summary, clear preserves selected leaf and draft, leaving a pending manual compression does not write',
  );
  assert.deepEqual(errors, []);
} finally {
  await browser?.close();
  await vite?.close();
  await fs.rm(cacheDir, { recursive: true, force: true });
}

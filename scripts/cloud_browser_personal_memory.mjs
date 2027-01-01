// Launched only by server/test/personal_memory_test.dart with its isolated hub.
import assert from 'node:assert/strict';
import path from 'node:path';
import fs from 'node:fs/promises';
import os from 'node:os';
import { fileURLToPath } from 'node:url';
const root = fileURLToPath(new URL('../web_client/', import.meta.url));
const { createServer } = await import(path.join(root, 'node_modules/vite/dist/node/index.js'));
const { chromium, webkit } = await import(process.env.PLAYWRIGHT);
const engine = process.env.WEBKIT ? webkit : chromium;
const target = process.env.MEMORY_TEST_ORIGIN;
assert.match(target, /^http:\/\/127\.0\.0\.1:\d+$/);
assert.ok(process.env.MEMORY_TEST_SESSION);
const cacheDir = await fs.mkdtemp(path.join(os.tmpdir(), 'anx-memory-'));
const html = `<!doctype html><html lang="zh-CN"><head><meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1"></head>
<body><main id="root" style="height:100dvh"></main><script type="module">
import React from 'react';
import {createRoot} from 'react-dom/client';
import {MemoryRouter} from 'react-router-dom';
import {QueryClient,QueryClientProvider} from '@tanstack/react-query';
import {AiPage} from '/src/pages/AiPage.tsx';
import {AutomaticMemory,PersonalMemory} from '/src/components/PersonalMemory.tsx';
import {api} from '/src/api/client.ts';
import {openWebState} from '/src/api/webStateApi.ts';
import {useSyncEvents} from '/src/api/useSyncEvents.ts';
import {aiTabChoice} from '/src/api/sessionChoice.ts';
import '/src/index.css';
const me = await api.me();
await openWebState(me);
const client = new QueryClient();
client.setQueryData(['auth','me'], me);
const h=React.createElement;
const panel = location.search==='?settings' ? h(AutomaticMemory)
  : location.search==='?memory' ? h(PersonalMemory,{sessionId:aiTabChoice().id}) : h(AiPage);
const router=h(MemoryRouter,{initialEntries:['/ai']},panel);
function Connected() {
  useSyncEvents({enabled:true,currentDeviceId:me.deviceId});
  return router;
}
createRoot(document.querySelector('#root')).render(h(QueryClientProvider,{client},h(Connected)));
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
            if (req.url?.split('?')[0] !== '/test-memory.html') return next();
            res.setHeader('content-type', 'text/html');
            res.end(await server.transformIndexHtml('/test-memory.html', html));
          });
        },
      },
    ],
    logLevel: 'error',
  });
  await vite.listen();
  const url = vite.resolvedUrls.local[0] + 'test-memory.html';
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
  const ctx = await browser.newContext({ viewport: { width: 320, height: 760 }, serviceWorkers: 'block' });
  const errors = [];
  await ctx.addCookies([{
    name: 'anx_session', value: process.env.MEMORY_TEST_SESSION, httpOnly: true, url: new URL(url).origin + '/',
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
  page.setDefaultTimeout(9500);
  page.on('pageerror', (err) => {
    errors.push(err.message);
    console.error(err.message);
  });
  const button = (name, scope = page) => scope.getByRole('button', { name, exact: true });
  const memory = async () => {
    await page.goto(url + '?memory');
    await button('新增记忆').waitFor();
  };
  const entry = (text) => page.locator('article').filter({ has: page.locator('label').filter({ hasText: text }) });
  const narrow = async () => {
    assert.equal(await page.evaluate(() => document.documentElement.scrollWidth > innerWidth), false);
  };
  const add = async (text, tag, source) => {
    await button('新增记忆').click();
    await page.getByLabel('记忆内容').fill(text);
    await page.getByLabel('记忆标签').fill(tag);
    await page.getByLabel('来源').fill(source);
    await button('保存记忆').click();
    await entry(text).waitFor();
  };
  await memory();
  const longText = 'long-origin'.repeat(120) + 'last-marker';
  const longSource = 'source'.repeat(36) + 'long-source-end';
  await add(longText, 'one', longSource);
  await narrow();
  await page.reload();
  await entry(longText).waitFor();
  await entry(longText).getByText(/long-source-end/).waitFor();
  await narrow();
  page.once('dialog', (d) => d.accept());
  await button('忘记', entry(longText)).click();
  await entry(longText).waitFor({ state: 'detached' });
  assert.equal(await page.locator('[role="alert"]').count(), 0);
  console.log('PASS 320px long content and source retain their final markers after reload, forget removes both');
  await add('secret-one', 'A，B,A', 'private-origin');
  await add('secret-two', 'B,C', 'another-origin');
  await button('暂停', entry('secret-one')).click();
  await button('已暂停').click();
  await entry('secret-one').waitFor();
  assert.equal(await entry('secret-two').count(), 0);
  await button('全部').click();
  const search = page.getByLabel('搜索记忆');
  await search.fill('private-origin');
  assert.equal(await entry('secret-two').count(), 0);
  await search.fill('');
  await entry('secret-one').getByRole('checkbox').check();
  await button('全选当前结果').click();
  await button('合并记忆').click();
  assert.deepEqual((await page.getByLabel('记忆标签').inputValue()).split(', ').sort(), ['A','B','C']);
  assert.equal(await page.getByLabel('允许在当前云库选用').isChecked(), false);
  await page.getByLabel('记忆内容').fill('joined');
  await button('确认合并').click();
  await entry('joined').waitFor();
  await page.reload();
  await button('编辑', entry('joined')).click();
  await page.getByLabel('记忆内容').fill('edited-joint');
  await button('保存记忆').click();
  await entry('edited-joint').waitFor();
  await page.getByText('查看手动编辑前的原文').click();
  page.once('dialog', (d) => d.dismiss());
  await button('撤回手动编辑').click();
  await entry('edited-joint').waitFor();
  page.once('dialog', (d) => d.accept());
  await button('撤回手动编辑').click();
  await entry('joined').waitFor();
  await page.getByText('查看合并前的原文').click();
  page.once('dialog', (d) => d.accept());
  await button('撤回合并').click();
  await entry('secret-one').waitFor();
  await button('启用', entry('secret-one')).waitFor();
  await button('暂停', entry('secret-two')).waitFor();
  await entry('secret-one').getByText(/private-origin/).waitFor();
  await entry('secret-two').getByText(/another-origin/).waitFor();
  console.log('PASS create, private source, tag union, filter, pause, merge, reload, edit, cancel and undo');
  await add('discard-one', 'a', 'temporary');
  await add('discard-two', 'b', 'temporary');
  await search.fill('temporary');
  await entry('discard-one').getByRole('checkbox').check();
  await button('全选当前结果').click();
  await button('暂停所选').click();
  await button('启用', entry('discard-two')).waitFor();
  await entry('discard-one').getByRole('checkbox').check();
  await button('全选当前结果').click();
  await button('启用所选').click();
  await button('暂停', entry('discard-two')).waitFor();
  await entry('discard-one').getByRole('checkbox').check();
  await button('全选当前结果').click();
  page.once('dialog', (d) => d.accept());
  await button('忘记所选').click();
  await page.getByText('没有匹配的记忆').waitFor();
  await search.fill('');
  await entry('secret-two').waitFor();
  console.log('PASS select all matching, pause, enable and forget only filtered records');
  await page.goto(url);
  const toggle = page.getByRole('checkbox', { name: '记忆', exact: true });
  await page.getByLabel('输入你的阅读问题…').waitFor();
  assert.equal(await toggle.count(), 0);
  await page.getByLabel('输入你的阅读问题…').fill('Review the selected preference.');
  await button('发送').click();
  await page.getByText('saved answer', { exact: true }).first().waitFor();
  assert.equal(await page.getByText(/^已附带 \d+ 条记忆$/).count(), 0);
  console.log('PASS memory is off by default and has no chat switch');
  await page.goto(url + '?settings');
  await page.getByText('记忆 · 当前云库', { exact: true }).click();
  const enabled = page.getByLabel('开启记忆');
  assert.equal(await enabled.isChecked(), false);
  await page.getByText('提取模型 · memory').waitFor();
  const rule = page.getByLabel('自动记忆规则');
  const longRule = 'Long rule. '.repeat(130) + 'last-rule-marker';
  await rule.fill(longRule);
  await button('保存记忆设置').click();
  await page.getByText('已保存记忆设置').waitFor();
  await page.reload();
  await page.getByText('记忆 · 当前云库', { exact: true }).click();
  assert.equal(await rule.inputValue(), longRule);
  await narrow();
  await rule.fill('Save only durable preferences.');
  await enabled.check();
  await button('保存记忆设置').click();
  await page.getByText('已保存记忆设置').waitFor();
  await page.getByText('查看生效记忆（1 条）', { exact: true }).click();
  assert.deepEqual(await page.getByLabel('生效记忆').locator('li').allTextContents(), ['secret-two']);
  if (process.env.EVIDENCE) await page.screenshot({ path: path.join(process.env.EVIDENCE, 'settings.png'), fullPage: true });
  await page.goto(url);
  await page.getByText('saved answer', { exact: true }).first().waitFor();
  assert.equal(await toggle.count(), 0);
  const create = page.getByTestId('ai-new-session-btn');
  if (!await create.isVisible()) await button('会话列表').click();
  await create.click();
  await page.getByText('saved answer', { exact: true }).first().waitFor({ state: 'detached' });
  assert.equal(await toggle.count(), 0);
  await page.getByLabel('输入你的阅读问题…').fill('I prefer short examples.');
  await button('发送').click();
  await page.getByText('已附带 1 条记忆', { exact: true }).waitFor();
  assert.equal(await page.getByText(/本轮将附带|查看生效记忆/).count(), 0);
  // A saved reply can finish before extraction. Leave the chat immediately
  // and wait for the cloud receipt, without relying on a chat stream notice.
  await page.goto(url + '?settings');
  await page.getByText('记忆 · 当前云库', { exact: true }).click();
  await page.getByText(/上次检查.*新增 1 条/).waitFor();
  await page.getByText('当前云库记录的调用 2（含核对） · 输入 38 · 输出 4', { exact: false }).waitFor();
  if (process.env.EVIDENCE) await page.screenshot({ path: path.join(process.env.EVIDENCE, 'report.png'), fullPage: true });
  await memory();
  const extracted = entry('I prefer short examples.');
  await extracted.getByText('来源提问').waitFor();
  assert.equal(await extracted.count(), 1);
  assert.equal(await extracted.getByRole('link', { name: '来源提问' }).count(), 1);
  const source = await extracted.getByRole('link', { name: '来源提问' }).getAttribute('href');
  assert.match(source, /^\/ai\?session=.+&message=.+$/);
  await narrow();
  assert.equal(await page.evaluate(() => document.documentElement.scrollWidth > innerWidth), false);
  if (process.env.EVIDENCE) await page.screenshot({ path: path.join(process.env.EVIDENCE, 'personal.png') });
  await page.goto(url + '?settings');
  await page.getByText('记忆 · 当前云库', { exact: true }).click();
  await page.getByText('查看生效记忆（2 条）', { exact: true }).waitFor();
  await page.getByText('当前云库记录的调用 2（含核对） · 输入 38 · 输出 4', { exact: false }).waitFor();
  const other = await browser.newContext({ viewport: { width: 390, height: 800 }, serviceWorkers: 'block' });
  await other.addCookies([{
    name: 'anx_session', value: process.env.MEMORY_PEER_SESSION, httpOnly: true, url: new URL(url).origin + '/',
  }]);
  await other.route('**/*', (route) =>
    new URL(route.request().url()).origin === new URL(url).origin ? route.continue() : route.abort(),
  );
  const second = await other.newPage();
  second.setDefaultTimeout(9500);
  second.on('pageerror', err => errors.push(err.message));
  await second.goto(url + '?settings');
  await second.getByText('记忆 · 当前云库', { exact: true }).click();
  await second.getByText('提取模型 · memory').waitFor();
  assert.equal(await second.getByLabel('开启记忆').isChecked(), true);
  assert.equal(await second.getByLabel('自动记忆规则').inputValue(), 'Save only durable preferences.');
  await second.getByText(/上次检查.*新增 1 条/).waitFor();
  assert.equal(await second.getByRole('link', { name: '查看这次提问' }).getAttribute('href'), source);
  await second.getByText('当前云库记录的调用 2（含核对） · 输入 38 · 输出 4', { exact: false }).waitFor();
  // Start two edits from the same revision. Hold the first browser's
  // request until the second saves, to exercise the server's 409 path.
  await memory();
  await second.goto(url + '?memory');
  await button('编辑', entry('secret-one')).click();
  await page.getByLabel('记忆内容').fill('owner-edited');
  const peerEntry = second.locator('article').filter({ has: second.locator('label').filter({ hasText: 'secret-one' }) });
  await button('编辑', peerEntry).click();
  await second.getByLabel('记忆内容').fill('peer-edited');
  await second.getByLabel('记忆标签').fill('preserved-tag');
  await second.getByLabel('来源').fill('peer-source');
  const change = '**/api/reading-data/memories/change';
  let release;
  const wait = new Promise(resolve => { release = resolve; });
  await page.route(change, async route => { await wait; await route.continue(); }, { times: 1 });
  const held = page.waitForRequest(change);
  const conflict = page.waitForResponse(change);
  await button('保存记忆').click();
  await held;
  try {
    await button('保存记忆', second).click();
    await second.getByText('peer-edited', { exact: true }).waitFor();
  } finally { release(); }
  assert.equal((await conflict).status(), 409);
  await page.getByRole('alert').getByText('peer-edited', { exact: true }).waitFor();
  assert.equal(await page.getByLabel('记忆内容').inputValue(), 'owner-edited');
  assert.equal(await button('保存记忆').isDisabled(), true);
  await narrow();
  if (process.env.EVIDENCE) await page.screenshot({ path: path.join(process.env.EVIDENCE, 'conflict.png'), fullPage: true });
  await button('保留输入，按最新版本继续编辑').click();
  assert.equal(await page.getByLabel('记忆内容').inputValue(), 'owner-edited');
  assert.equal(await page.getByLabel('记忆标签').inputValue(), 'preserved-tag');
  assert.equal(await page.getByLabel('来源').inputValue(), 'peer-source');
  await button('保存记忆').click();
  await entry('owner-edited').waitFor();
  await second.getByText('owner-edited', { exact: true }).waitFor();
  for (const [current, original] of [['owner-edited','peer-edited'], ['peer-edited','secret-one']]) {
    const record = entry(current);
    await record.getByText('查看手动编辑前的原文').click();
    page.once('dialog', d => d.accept());
    await button('撤回手动编辑', record).click();
    await entry(original).waitFor();
  }
  await entry('secret-one').getByText(/private-origin/).waitFor();
  await button('启用', entry('secret-one')).waitFor();
  console.log('PASS true 409 between browsers, current source and tags retained with draft, live peer update, undo both edits');
  await page.goto(url + '?settings');
  await page.getByText('记忆 · 当前云库', { exact: true }).click();
  await button('恢复默认规则').click();
  assert.equal(await page.getByLabel('自动记忆规则').inputValue(), '');
  await enabled.uncheck();
  await button('保存记忆设置').click();
  await page.getByText('已保存记忆设置').waitFor();
  await page.reload();
  await page.getByText('记忆 · 当前云库', { exact: true }).click();
  assert.equal(await enabled.isChecked(), false);
  assert.deepEqual(errors, []);
  console.log(
    'PASS paused memory excluded, one extraction and one comparison after leaving chat, exact source, cloud rules and usage across two browsers, reset',
  );
} finally {
  await browser?.close();
  await vite?.close();
  await fs.rm(cacheDir, { recursive: true, force: true });
}

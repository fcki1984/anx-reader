// Exercise both production chat entry points with an in-memory conversation.
// Only the disposable Vite origin may be contacted. No API or model is needed.
import assert from 'node:assert/strict';
import path from 'node:path';
import fs from 'node:fs/promises';
import os from 'node:os';
import { fileURLToPath } from 'node:url';

const root = fileURLToPath(new URL('../web_client/', import.meta.url));
const { createServer } = await import(path.join(root, 'node_modules/vite/dist/node/index.js'));
const { chromium, webkit } = await import(process.env.PLAYWRIGHT);
const engine = process.env.WEBKIT ? webkit : chromium;
const cacheDir = await fs.mkdtemp(path.join(os.tmpdir(), 'anx-reply-'));
const response = [
  '普通 Markdown **起点**',
  '```pick',
  '# 选择话题',
  '- 第一项',
  '- 第二项',
  '- 第三项',
  '```',
  '```compare',
  '- 一条出处 [1]',
  '- 合并出处 [来源：1、99]',
  '- 代码 `[1]`',
  '```',
  '```mindmap',
  '# 全书结构',
  '- 分支甲',
  '  - 叶子甲',
  '    - 细节甲',
  '- 分支乙',
  '```',
  '```cards',
  '# 两道题',
  '- 甲题 => 甲答案 [1]',
  '- 乙题 => 乙答案',
  '```',
  '![not loaded](https://example.invalid/test)',
  '```pick',
  '- 未完成',
].join('\n');
const session = {
  id: 'saved',
  title: '合成对话',
  bookKey: 'a',
  updatedAtMs: 1,
  revision: 42,
  scope: 'whole_book',
  messages: [
    { role: 'user', id: 'user', content: '用卡片讨论这本书' },
    {
      role: 'assistant',
      id: 'answer',
      content: response,
      citations: [
        {
          index: 1,
          bookKey: 'a',
          bookTitle: '合成读本',
          chapter: '第一章',
          locator: 'pos',
          excerpt: '本轮出处原文',
        },
      ],
    },
  ],
};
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
const record = ${JSON.stringify(session)};
api.listBooks=async()=>({books:[{bookKey:'a',title:'合成读本',author:'CI',format:'epub'}]});
api.listAiSessions=async()=>({sessions:[record]});
api.listAiTurns=async()=>({turns:[]});
api.getServicesConfig=async()=>({ai:{providers:[]}});
api.listReadingData=async kind=>({kind,items:[]});
window.copied=[];
Object.defineProperty(navigator,'clipboard',{value:{writeText:async text=>window.copied.push(text)}});
const h=React.createElement;
const panel=location.search==='?book' ? h(InBookAiPanel,{
  bookKey:'a',bookTitle:'合成读本',currentCfi:'pos',chapterTitle:'第一章',
  initialSession:record.id,
  getChapterText:async()=>'',onClose:()=>{},onJumpToLocator:()=>{}
}) : h(AiPage);
const router=h(MemoryRouter,{initialEntries:['/ai?session=saved']},panel);
createRoot(document.querySelector('#root')).render(h(QueryClientProvider,{client:new QueryClient()},router));
</script></body></html>`;
let browser, vite;
try {
  vite = await createServer({
    root,
    cacheDir,
    optimizeDeps: { entries: ['src/pages/AiPage.tsx', 'src/reader/InBookAiPanel.tsx'] },
    server: { host: '127.0.0.1', port: 0, hmr: false, watch: null },
    plugins: [
      {
        name: 'synthetic-reader',
        configureServer(server) {
          server.middlewares.use(async (req, res, next) => {
            if (req.url?.split('?')[0] !== '/test-reply.html') return next();
            res.setHeader('content-type', 'text/html');
            res.end(await server.transformIndexHtml('/test-reply.html', html));
          });
        },
      },
    ],
    logLevel: 'error',
  });
  await vite.listen();
  const url = vite.resolvedUrls.local[0] + 'test-reply.html';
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
  for (const entry of ['global', 'book']) {
    const ctx = await browser.newContext({ viewport: { width: 390, height: 800 }, serviceWorkers: 'block' });
    const errors = [];
    await ctx.route('**/*', (route) => {
      const target = new URL(route.request().url());
      if (target.origin === new URL(url).origin && route.request().method() === 'GET' &&
          target.pathname === '/api/preferences/values/ai')
        return route.fulfill({ json: { values: {}, conflicts: [] } });
      if (target.origin !== new URL(url).origin || target.pathname.startsWith('/api/')) {
        errors.push(target.pathname);
        return route.abort();
      }
      return route.continue();
    });
    const page = await ctx.newPage();
    page.on('pageerror', (err) => {
      errors.push(err.message);
      console.error(err.message);
    });
    page.setDefaultTimeout(12000);
    await page.goto(url + '?' + entry);
    const block = (kind) => page.locator('[data-reply="' + kind + '"]');
    const button = (scope, name) => scope.getByRole('button', { name, exact: true });
    await block('pick').waitFor();
    assert.equal(await page.locator('[data-reply]').count(), 4);
    await page.getByText('- 未完成', { exact: true }).waitFor();
    const draft = page.locator('textarea:visible').first();
    await draft.fill('已有草稿');
    await block('pick').getByLabel('第三项').check();
    await block('pick').getByLabel('第一项').check();
    assert.equal(await draft.inputValue(), '已有草稿');
    await button(block('pick'), '加入输入框').click();
    assert.equal(await draft.inputValue(), '已有草稿\n第一项\n第三项');
    await block('compare').getByText('[99] 出处不可用', { exact: true }).waitFor();
    await block('compare').getByText('未标注出处').waitFor();
    await button(block('compare'), '一条出处 [1]').click();
    const preview = page.getByRole('dialog', { name: '出处预览' });
    await preview.getByText('本轮出处原文').waitFor();
    await button(preview, '关闭').click();
    const map = block('mindmap');
    await button(map, '分支甲').click();
    assert.equal(await map.getByText('细节甲', { exact: false }).count(), 0);
    await button(map, '全屏查看').click();
    const full = page.getByRole('dialog', { name: '完整思维导图' });
    await full.getByText('细节甲', { exact: true }).waitFor();
    if (process.env.EVIDENCE && entry === 'book')
      await page.screenshot({ path: path.join(process.env.EVIDENCE, 'map.png') });
    await button(full, '复制大纲').click();
    await button(full, '关闭导图').click();
    const cards = block('cards');
    assert.equal(await cards.getByText('甲答案 [1]').count(), 0);
    await button(cards, '显示答案').click();
    await button(cards, '【1】').click();
    await preview.getByText('本轮出处原文').waitFor();
    await button(preview, '关闭').click();
    await button(cards, '已掌握').click();
    await cards.getByText('已掌握 1/2').waitFor();
    await cards.getByText('乙题', { exact: true }).waitFor();
    await button(cards, '上一张').click();
    await cards.getByText('甲答案 [1]').waitFor();
    await button(cards, '复制 Markdown').click();
    await button(cards, '复制 Anki CSV').click();
    const copied = await page.evaluate(() => window.copied);
    assert.deepEqual(copied, [
      '# 全书结构\n\n- 分支甲\n  - 叶子甲\n    - 细节甲\n- 分支乙',
      '# 两道题\n\n## 1. 甲题\n\n**Answer:** 甲答案 [1]\n\n## 2. 乙题\n\n**Answer:** 乙答案',
      'Front,Back,Tags\n"甲题","甲答案 [1]","两道题"\n"乙题","乙答案","两道题"',
    ]);
    assert.equal(await draft.inputValue(), '已有草稿\n第一项\n第三项');
    assert.equal(await page.evaluate(() => document.documentElement.scrollWidth > innerWidth), false);
    assert.deepEqual(errors, []);
    if (process.env.EVIDENCE)
      await page.screenshot({ path: path.join(process.env.EVIDENCE, entry + '.png') });
    console.log(
      'PASS',
      entry,
      'pick + draft, scoped comparison, complete map, cards, exports, no API writes, external calls or model requests',
    );
    await ctx.close();
  }
} finally {
  await browser?.close();
  await vite?.close();
  await fs.rm(cacheDir, { recursive: true, force: true });
}

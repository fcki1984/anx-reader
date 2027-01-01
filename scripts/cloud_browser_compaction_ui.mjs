// Disposable Vite and synthetic cloud reports only. Run from the repository root.
import { createServer } from '../web_client/node_modules/vite/dist/node/index.js';
import { mkdir, mkdtemp, rm } from 'node:fs/promises';
import { tmpdir } from 'node:os';
import { resolve } from 'node:path';
import assert from 'node:assert/strict';

const { chromium, webkit } = await import(process.env.PLAYWRIGHT_CORE || process.env.PLAYWRIGHT || 'playwright-core');
const cacheDir = await mkdtemp(resolve(tmpdir(), 'anx-compact-ui-'));
const server = await createServer({
  root: resolve('web_client'),
  cacheDir,
  logLevel: 'error',
  plugins: [
    {
      name: 'mock-only',
      configResolved(config) {
        config.server.proxy = undefined;
      },
      configureServer(s) {
        s.middlewares.use('/api', (_, res) => res.end('{}'));
      },
    },
  ],
  server: { host: '127.0.0.1', port: 0, watch: null, hmr: false },
});
const out = process.env.EVIDENCE;
const entries = {};
const resultKey = 'autoCompact-result-v1.local';
const session = {
  id: 'local',
  revision: 7,
  title: '灯塔往事',
  serviceId: 'demo',
  model: 'test',
  activeTip: 3,
  leaves: [3, 5],
  contextSummary: { throughId: 'a', text: '已保存的旧灯塔摘要' },
  contextSummaries: [
    { throughId: 'sibling', text: '另一条路径的私有摘要' },
    { throughId: 'a', text: '已保存的旧灯塔摘要' },
  ],
  messages: [
    { role: 'user', id: 'q', content: '故事发生在哪里？' },
    { role: 'assistant', id: 'a',
      toolSteps: [{ name: 'assistant_progress', status: 'success', text: '仅在步骤中的灯塔' }],
      content: 'İstanbul 🌊 在海边。蓝宝石。\n\n' + '第一组实验记录。\n\n'.repeat(120)
        + '第二处 **蓝**宝石。\n\n'
        + '```mindmap\n- 导图根部\n  - 城市分章\n    - 深层灯芯\n- 独立段落\n```\n\n'
        + '```cards\n- 第一张问句 => 第一张答案\n- 第二张问句 => 日照时长\n```\n\n'
        + '```pick\n- 自选主题\n- 未选主题\n```\n\n'
        + 'İzmir 🌅\n\n' + '第二组实验记录。\n\n'.repeat(80) },
    { role: 'user', id: 'next', content: '它建于哪一年？' },
    { role: 'assistant', id: 'last', content: '1897 年。', usage: {
      trimmedMessages: 2,
      compaction: { decisions: [{
        stage: 'before', action: 'applied', reason: 'trigger', beforeTokens: 7600, afterTokens: 2680,
        requests: 1, usage: { inputTokens: 830, outputTokens: 94 },
      }] },
    } },
    { role: 'user', id: 'elsewhere', content: '另一条路径的隐藏问题', parent: 1 },
    { role: 'assistant', id: 'sibling', content: '另一条路径的隐藏答复' },
  ],
};
let browser, page;
const snap = async (name) => {
  if (out) await page.screenshot({ path: resolve(out, name + '.png') });
};
try {
  if (out) await mkdir(out, { recursive: true });
  await server.listen();
  const origin = 'http://127.0.0.1:' + server.httpServer.address().port;
  browser = process.env.WEBKIT ? await webkit.launch({ executablePath: process.env.WEBKIT })
    : await chromium.launch({ executablePath: process.env.CHROME, args: ['--disable-gpu', '--no-sandbox'] });
  console.log(process.env.WEBKIT ? 'WebKit' : 'Chromium', browser.version());
  page = await browser.newPage({ viewport: { width: 1024, height: 900 }, reducedMotion: 'reduce' });
  page.setDefaultTimeout(7500);
  const errors = [];
  page.on('pageerror', (e) => errors.push(e.message));
  await page.addInitScript(() => {
    window.EventSource = class extends EventTarget {
      constructor() {
        super();
        window.events = this;
        setTimeout(() => this.dispatchEvent(new Event('ready')), 5);
      }
      close() {}
    };
  });
  let revision = 0;
  await page.route('**/*', (route) => {
    const req = route.request(),
      url = new URL(req.url()),
      path = url.pathname;
    if (url.origin !== origin) {
      errors.push('External request');
      return route.abort();
    }
    if (!path.startsWith('/api/')) return route.continue();
    const json = (data) => route.fulfill({ json: data });
    if (path === '/api/auth/me') return json({ deviceId: 'tab', libraryId: 'test', generation: '1' });
    if (path === '/api/web/state') {
      if (req.method() === 'GET') return json({ entries, revision, full: true });
      const sent = {};
      for (const { key, value } of req.postDataJSON().updates) {
        if (key === resultKey) errors.push('browser wrote hub report');
        sent[key] = value;
        if (value === null) delete entries[key];
        else entries[key] = value;
      }
      return json({ entries: sent, baseRevision: revision, revision: ++revision });
    }
    if (path === '/api/services/config')
      return json({
        revision: 1,
        ai: {
          activeProviderId: 'demo',
          providers: [
            { id: 'demo', name: '合成服务', model: 'test', baseUrl: origin + '/unused', protocol: 'openai',
              contextLimit: 8192 },
          ],
        },
        translate: {
          provider: 'ai',
          baseUrl: '',
          sourceLang: 'auto',
          targetLang: 'zh',
          defaultMode: 'off',
          stackedMobile: true,
        },
        tts: { engine: 'browser', baseUrl: '', voice: '', speed: 1 },
      });
    if (path === '/api/ai/sessions') return json({ sessions: [session] });
    if (path.startsWith('/api/ai/') && req.method() !== 'GET') errors.push('Unexpected request: ' + path);
    return json({
      items: [],
      groups: [],
      tags: [],
      notes: [],
      books: [],
      themes: [],
      values: {},
      conflicts: [],
      payload: {},
      turns: [],
    });
  });
  await page.goto(origin + '/settings?section=ai&item=compression');
  const label = (name) => page.getByLabel(name);
  const text = (name) => page.getByText(name, { exact: true });
  const enabled = label('自动压缩长对话');
  assert.equal(await enabled.isChecked(), false);
  assert.equal(await label('按关键词回忆已压缩的对话').isChecked(), false);
  await enabled.check();
  assert.equal(await enabled.count(), 1);
  const advanced = text('压缩规则与高级设置');
  await advanced.click();
  for (const name of ['每批次轮数', '每批材料上限', '摘要输出上限']) {
    assert.equal(await label(name).inputValue(), '');
    assert.equal(await label(name).getAttribute('placeholder'), '自动');
  }
  assert.equal(await label('摘要要求').getAttribute('maxlength'), null);
  const trigger = label('常规触发占用'),
    release = label('压缩后目标');
  const early = page.getByText('达到 45% 就先生成摘要');
  assert.equal(await release.inputValue(), '37.5');
  await early.waitFor();
  await trigger.fill('45');
  await page.getByText('仍按常规阈值生成摘要').waitFor();
  await trigger.fill('90');
  await release.fill('45');
  await early.waitFor({ state: 'hidden' });
  await page.getByText('仍按常规阈值生成摘要').waitFor();
  await snap('01-fallback');
  await release.fill('37.5');
  await early.waitFor();
  await label('闲置时间').fill('0');
  await early.waitFor({ state: 'hidden' });
  await label('闲置时间').fill('30');
  assert.equal(await label('工具线索交接轮数').inputValue(), '');
  assert.equal(await label('工具线索交接轮数').getAttribute('placeholder'), '随保留轮数');
  await page.getByText('同一分支的工具线索最多沿用 6 轮').waitFor();
  await label('尽量保留最近轮数').fill('12');
  await page.getByText('同一分支的工具线索最多沿用 12 轮').waitFor();
  await label('尽量保留最近轮数').fill('0');
  await page.getByText('已停用跨轮工具交接。').waitFor();
  await label('尽量保留最近轮数').fill('5');
  await label('工具线索交接轮数').fill('0');
  await page.getByText('已停用跨轮工具交接。').waitFor();
  await label('工具线索交接轮数').fill('');
  await page.getByText('同一分支的工具线索最多沿用 5 轮').waitFor();
  await label('工具线索交接轮数').fill('2');
  await label('优先保留最近工具步数').fill('3');
  await label('闲置后触发占用').fill('46.25');
  await page.getByText('达到 46.25% 就先生成摘要').waitFor();
  await label('尽量保留最近轮数').fill('0');
  await page.getByText('可压缩全部已完成的问答。', { exact: false }).waitFor();
  await label('尽量保留最近轮数').fill('3');
  await page.getByText('尽量保留最近 3 轮原文').waitFor();
  await page.getByText('同一分支的工具线索最多沿用 2 轮').waitFor();
  await snap('02-stages');
  await text('保存压缩设置').click();
  await text('已保存').waitFor();
  const { stamp: policyStamp, recent, toolRecent, handoffTurns } = JSON.parse(entries['autoCompact-v1']);
  assert.equal(toolRecent, 3);
  assert.equal(handoffTurns, 2);
  assert.equal(recent, 3);
  assert(policyStamp);
  await page.goto(origin + '/ai?session=local');
  const savedAnswer = page.locator('[data-chat-row="last"]');
  const disclosure = savedAnswer.getByText('本轮上下文', { exact: true });
  await disclosure.click();
  await savedAnswer.getByText(/压缩前 7600.*压缩后 2680/).waitFor();
  await savedAnswer.getByText(/摘要用量.*输入 830.*输出 94.*缓存命中 未提供/).waitFor();
  await savedAnswer.getByText(/已跳过最早的 2 条历史消息.*原文仍保存在会话中/).waitFor();
  await disclosure.click();
  await page.locator('summary[aria-label="会话菜单"]').click();
  await text('压缩上下文').click();
  const dialog = page.getByRole('dialog', { name: '会话压缩' });
  await dialog.getByText('已启用自动压缩').waitFor();
  await dialog.getByText('会话预算 · 8192 tokens', { exact: true }).waitFor();
  await dialog.getByText('已保存的旧灯塔摘要', { exact: true }).waitFor();
  assert.equal(await dialog.getByText('另一条路径的私有摘要', { exact: true }).count(), 0);
  await page.evaluate(async () => (await import('/src/api/cloudState.ts')).cloudState.flush());
  const push = async (patch) => {
    entries[resultKey] = JSON.stringify({
      revision: 7,
      messageId: 'last',
      policyStamp,
      sessionStamp: '',
      managed: true,
      ...patch,
    });
    await page.evaluate(
      (revision) =>
        window.events.dispatchEvent(new MessageEvent('web-state', { data: JSON.stringify({ revision }) })),
      ++revision,
    );
  };
  const tools = { covered: 6, retained: 2 };
  await push({ toolCompaction: tools });
  await dialog.getByText('本轮在本地归纳了 6 个').waitFor();
  assert.equal(await dialog.getByText('自动摘要 · 下一问发送时使用').count(), 0);
  const report = {
    toolCompaction: tools,
    checkpoint: { throughId: 'last', text: '早期对话提到海边的灯塔。' },
    reason: 'after',
    applied: 'cold',
    partial: true,
  };
  await push(report);
  await dialog.getByText('本轮已使用闲置后续聊时生成的摘要').waitFor();
  await dialog.getByText('回答结束后已生成自动摘要').waitFor();
  await dialog.getByText('本次仅压缩了部分早期对话').waitFor();
  await text(report.checkpoint.text).waitFor();
  await snap('03-live-report');
  await page.setViewportSize({ width: 320, height: 780 });
  await snap('04-narrow');
  assert(await dialog.evaluate((el) => el.clientWidth >= el.scrollWidth));
  await push({ reason: 'before', applied: 'before' });
  await dialog.getByText('本轮已使用提问前生成的摘要').waitFor();
  await push({ reason: 'cold', failed: true });
  await dialog.getByText('闲置后续聊时未能完成压缩').waitFor();
  await push({ reason: 'before', failed: true });
  await dialog.getByText('提问前未能完成压缩').waitFor();
  assert.equal(await text(report.checkpoint.text).count(), 0);
  await push({ ...report, messageId: 'other' });
  await dialog.getByText('提问前未能完成压缩').waitFor({ state: 'hidden' });
  assert.equal(await text(report.checkpoint.text).count(), 0);
  const receipt = {
    decisions: [
      { stage: 'before', action: 'applied', reason: 'idle', idleMinutes: 45,
        beforeTokens: 7000, afterTokens: 2840, windowTokens: 8192, targetTokens: 3072,
        triggerTokens: 3789, reservedTokens: 1100, inputTokens: 5890, throughId: 'a', requests: 2,
        usage: { inputTokens: 640, outputTokens: 84, cacheReadTokens: 0 } },
      { stage: 'after', action: 'deferred', reason: 'warm', cacheReadTokens: 892, inputTokens: 2600 },
    ],
    handoff: { throughId: 'a', used: true, remaining: 1, partial: true },
    toolCompaction: { covered: 8, retained: 2, summarized: 5, requests: 2, failed: true,
      prefixRequests: 1, usage: { inputTokens: 2123, outputTokens: 55, cacheReadTokens: 0 } },
  };
  await push(receipt);
  await dialog.getByText(/压缩前 7000.*压缩后 2840.*8192/).waitFor();
  await dialog.getByText(/参考请求输入 5890.*缓存命中 未提供/).waitFor();
  await dialog.getByText(/参考请求输入 2600.*缓存命中 892/).waitFor();
  await dialog.getByText(/摘要用量.*输入 640.*输出 84.*缓存命中 0/).waitFor();
  await dialog.getByText(/短期交接.*已使用.*还可沿用 1 轮/).waitFor();
  await dialog.getByText(/本轮对话模型另请求 2 次.*摘要覆盖 5 步/).waitFor();
  await dialog.getByText(/工具摘要未全部完成/).waitFor();
  await dialog.getByText(/工具摘要用量.*输入 2123.*输出 55.*缓存命中 0/).waitFor();
  await dialog.getByText(/3 步只保留了公开结果预览/).waitFor();
  assert(await dialog.evaluate(el => el.scrollWidth <= el.clientWidth));
  await snap('05-decision');
  await push({ ...receipt, toolCompaction: { ...receipt.toolCompaction, evidenceOutsideWindow: true } });
  await dialog.getByText(/模型没有收到全部工具依据/).waitFor();
  assert.equal(await dialog.getByText(/3 步只保留了公开结果预览/).count(), 0);
  await push({ ...receipt, handoff: { ...receipt.handoff, throughId: 'sibling' } });
  await dialog.getByText(/短期交接 · 本轮已使用/).waitFor({ state: 'hidden' });
  await dialog.getByRole('button', { name: '查看第 1 轮原问题' }).click();
  await dialog.waitFor({ state: 'hidden' });
  await page.getByRole('button', { name: '回到最新消息' }).waitFor();
  const nav = page.locator('.anx-turn-nav > summary');
  const search = page.getByLabel('输入轮次或关键词');
  const marks = page.locator('.anx-turn-matches mark');
  const highlight = () => page.evaluate(() => {
    const marked = CSS.highlights?.get('anx-turn-hit');
    return marked && [...marked].map(range => range.toString());
  });
  const atTop = node => node.evaluate(el =>
    Math.abs(el.getBoundingClientRect().top - el.closest('[data-chat-scroll]').getBoundingClientRect().top) < 3);
  const question = page.locator('[data-chat-row="q"]');
  assert(await atTop(question), 'the compression report must jump to the original question');
  await nav.click();
  await page.getByText('第 1 / 2 轮 · 前 1 轮已摘要', { exact: true }).waitFor();
  for (const phrase of ['仅在步骤', '另一条路径', '旧灯塔摘要']) {
    await search.fill(phrase);
    await text('当前分支没有匹配的轮次').waitFor();
  }
  await search.fill('1897');
  await text('当前分支没有匹配的轮次').waitFor();
  await text('作为文字查找').click();
  await text('1 轮 · 1 处').waitFor();
  await search.fill('实验记录');
  await text('显示更多').click();
  await text('已列出 1 轮 · 120 处').waitFor();
  await text('显示更多').click();
  await text('显示更多').click();
  await text('1 轮 · 200 处').waitFor();
  assert.deepEqual(await marks.allTextContents(), Array(200).fill('实验记录'));
  await marks.last().click();
  await search.waitFor({ state: 'hidden' });
  assert.deepEqual(await highlight(), ['实验记录']);
  const last = page.locator('[data-chat-row="a"] p').filter({ hasText: '第二组实验记录。' }).last();
  assert(await last.evaluate(node => {
    const box = node.getBoundingClientRect();
    const view = node.closest('[data-chat-scroll]').getBoundingClientRect();
    return box.top >= view.top && box.bottom <= view.bottom;
  }));
  await page.getByRole('button', { name: '返回第 1 轮' }).click();
  assert(await atTop(question));
  await nav.click();
  await search.fill('故事 蓝宝石');
  await text('1 轮 · 3 处').waitFor();
  await page.getByLabel('查找范围').selectOption('assistant');
  await text('当前分支没有匹配的轮次').waitFor();
  await search.fill('蓝宝石');
  await text('1 轮 · 2 处').waitFor();
  assert.deepEqual(await marks.allTextContents(), ['蓝宝石', '蓝宝石']);
  await snap('06-matches');
  await page.locator('.anx-turn-matches > button').nth(1).click();
  const strong = page.locator('[data-chat-row="a"] strong').filter({ hasText: '蓝' });
  await strong.waitFor();
  const visible = await strong.evaluate(node => {
    const box = node.getBoundingClientRect();
    const view = node.closest('[data-chat-scroll]').getBoundingClientRect();
    return box.top >= view.top && box.bottom <= view.bottom;
  });
  assert(visible, 'the second hit, split by Markdown, must be visible');
  assert.deepEqual(await highlight(), ['蓝宝石']);
  await snap('07-mark');
  await page.getByRole('button', { name: '返回第 1 轮' }).click();
  assert(await atTop(question));
  const go = async word => {
    await nav.click();
    await search.fill(word);
    await text('1 轮 · 1 处').waitFor();
    assert.deepEqual(await marks.allTextContents(), [word]);
    await search.press('Enter');
    await search.waitFor({ state: 'hidden' });
  };
  const back = async () => {
    await page.getByRole('button', { name: '返回第 1 轮' }).click();
    assert(await atTop(question));
  };
  const map = page.locator('[data-reply="mindmap"]');
  const cards = page.locator('[data-reply="cards"]');
  await map.getByRole('button', { name: '城市分章' }).click();
  await map.getByRole('button', { name: '导图根部' }).click();
  assert.equal(await map.getByText('深层灯芯').count(), 0);
  await nav.click();
  await text('首轮').click();
  await go('深层灯芯');
  await map.getByText('深层灯芯').waitFor();
  assert.deepEqual(await highlight(), ['深层灯芯']);
  await snap('08-map');
  await back();
  assert.equal(await map.getByText('深层灯芯').count(), 0);
  assert.equal(await map.getByRole('button', { name: '导图根部' }).getAttribute('aria-expanded'), 'false');
  await go('日照时长');
  await cards.getByText('第二张问句').waitFor();
  assert.equal(await cards.getByText('日照时长').count(), 0);
  await cards.getByText('关键词在这张卡片的答案中。', { exact: true }).waitFor();
  await cards.getByText('已掌握 0/2', { exact: true }).waitFor();
  await snap('09-card');
  await back();
  await cards.getByText('第一张问句').waitFor();
  await go('第二张问句');
  assert.deepEqual(await highlight(), ['第二张问句']);
  await go('第一张问句');
  assert.deepEqual(await highlight(), ['第一张问句']);
  await nav.click();
  await text('首轮').click();
  await go('未选主题');
  assert.deepEqual(await highlight(), ['未选主题']);
  assert.equal(await page.getByLabel('未选主题').isChecked(), false);
  await back();
  await page.locator('summary[aria-label="会话菜单"]').click();
  await text('压缩上下文').click();
  await dialog.getByRole('button', { name: '查看摘要覆盖的最后一答' }).click();
  await dialog.waitFor({ state: 'hidden' });
  assert(await atTop(page.locator('[data-chat-row="a"]')));
  await back();
  await page.locator('summary[aria-label="会话菜单"]').click();
  await text('压缩上下文').click();
  await dialog.getByRole('button', { name: '查看第一轮原问题' }).click();
  await dialog.waitFor({ state: 'hidden' });
  assert(await atTop(question));
  await nav.click();
  await page.getByRole('button', { name: '跳到第 1 轮回答' }).click();
  await page.getByRole('button', { name: '回到最新消息' }).click();
  await nav.click();
  await text('首轮').click();
  await page.getByRole('button', { name: '返回第 2 轮' }).waitFor();
  console.log('PASS original branch, summary sources, numeric text, all 200 matches, role and AND filters, Unicode offsets, split hit and return');
  console.log('PASS nested collapsed map and hidden flashcard found without revealing answers or changing selections, Back restored original view');
  console.log('PASS model budgets, opt-in, exact idle trigger, actual vs unknown cache, rolling tool summary, handoff and original question');
  assert.deepEqual(errors, []);
  console.log(
    'PASS threshold 45 boundaries, retained turns, managed tool-only, partial, applied cold, after, before failure and sibling report updates in open dialog through web-state, 320px, no AI calls',
  );
} catch (e) {
  if (page) {
    console.error((await page.locator('body').innerText()).slice(-1400));
    await snap('failure');
  }
  throw e;
} finally {
  await browser?.close();
  await server.close();
  await rm(cacheDir, { recursive: true, force: true });
}

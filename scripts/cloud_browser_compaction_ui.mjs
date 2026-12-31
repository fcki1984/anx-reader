// Disposable Vite and synthetic cloud reports only. Run from the repository root.
import { createServer } from '../web_client/node_modules/vite/dist/node/index.js';
import { mkdir } from 'node:fs/promises';
import { resolve } from 'node:path';
import assert from 'node:assert/strict';

const { chromium } = await import(process.env.PLAYWRIGHT_CORE || 'playwright-core');
const server = await createServer({
  root: resolve('web_client'),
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
  messages: [
    { role: 'user', id: 'q', content: '故事发生在哪里？' },
    { role: 'assistant', id: 'a', content: '在海边。' },
    { role: 'user', id: 'next', content: '它建于哪一年？' },
    { role: 'assistant', id: 'last', content: '1897 年。' },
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
  browser = await chromium.launch({ executablePath: process.env.CHROME, args: ['--disable-gpu', '--no-sandbox'] });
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
            { id: 'demo', name: '合成服务', model: 'test', baseUrl: origin + '/unused', protocol: 'openai' },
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
  await enabled.check();
  assert.equal(await enabled.count(), 1);
  const trigger = label('常规触发占用'),
    release = label('压缩后目标');
  const early = page.getByText('达到 45% 就先生成摘要');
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
  await label('尽量保留最近轮数').fill('3');
  await page.getByText('尽量保留最近 3 轮原文').waitFor();
  await snap('02-stages');
  await text('保存压缩设置').click();
  await text('已保存').waitFor();
  const { stamp: policyStamp, recent } = JSON.parse(entries['autoCompact-v1']);
  assert.equal(recent, 3);
  assert(policyStamp);
  await page.goto(origin + '/ai?session=local');
  await page.locator('summary[aria-label="会话菜单"]').click();
  await text('压缩上下文').click();
  const dialog = page.getByRole('dialog', { name: '会话压缩' });
  await dialog.getByText('已启用自动压缩').waitFor();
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
    checkpoint: { throughId: 'a', text: '早期对话提到海边的灯塔。' },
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
}

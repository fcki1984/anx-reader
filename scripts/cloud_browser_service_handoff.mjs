// Used only with the disposable loopback cloud in cloud_service_handoff_test.dart.
import { createServer } from '../web_client/node_modules/vite/dist/node/index.js';
import assert from 'node:assert/strict';
import { mkdir, mkdtemp, rm } from 'node:fs/promises';
import { tmpdir } from 'node:os';
import { join, resolve } from 'node:path';

const port = Number(process.env.ANX_SYNTHETIC_PORT);
const gateway = Number(process.env.ANX_SYNTHETIC_GATEWAY);
for (const n of [port, gateway]) assert(Number.isInteger(n) && n > 0 && n < 65536);
const { chromium, webkit } = await import(process.env.PLAYWRIGHT || 'playwright-core');
const kit = process.env.ENGINE === 'webkit';
const tmp = await mkdtemp(join(tmpdir(), 'anx-browser-config-'));
const host = '127.0.0.1';
const out = process.env.EVIDENCE;
const errors = [],
  sent = [];
const models = ['book-check', 'web-check', 'next-question', 'remember', 'summarize'];
let dev, browser, page;
try {
  dev = await createServer({
    root: resolve('web_client'),
    cacheDir: join(tmp, 'vite'),
    logLevel: 'error',
    server: {
      host,
      port: 0,
      watch: null,
      hmr: false,
      proxy: { '/api': { target: 'http://' + host + ':' + port } },
    },
  });
  await dev.listen();
  const origin = 'http://' + host + ':' + dev.httpServer.address().port;
  browser = await (kit ? webkit : chromium).launch({
    executablePath: process.env.CHROME,
    ...(kit
      ? {}
      : {
          args: ['--disable-gpu', '--no-sandbox', '--host-resolver-rules=MAP * ~NOTFOUND, EXCLUDE 127.0.0.1'],
        }),
  });
  console.log(kit ? 'WebKit' : 'Chromium', browser.version());
  page = await browser.newPage({ viewport: { width: 1360, height: 900 }, locale: 'zh-CN' });
  page.setDefaultTimeout(16000);
  page.on('pageerror', (e) => errors.push(e.message));
  await page.route('**/*', (route) => {
    const request = route.request(),
      url = new URL(request.url());
    if (url.origin !== origin) return route.abort();
    if (url.pathname.startsWith('/api/') && !['GET', 'HEAD'].includes(request.method())) {
      sent.push(request.method() + ' ' + url.pathname);
    }
    return route.continue();
  });
  const button = (name) => page.getByRole('button', { name, exact: true });
  const field = (name) => page.getByLabel(name, { exact: true });
  const ai = async (item) => {
    await page.goto(origin + '/settings?section=ai&item=' + item);
    await page.getByTestId('settings-save-ai-btn').waitFor();
  };
  const save = async () => {
    const response = page.waitForResponse(
      (r) => r.request().method() === 'PUT' && r.url().endsWith('/api/services/config'),
    );
    await page.getByTestId('settings-save-ai-btn').click();
    const saved = await response;
    assert.equal(saved.status(), 200);
    assert(!(await saved.text()).includes(process.env.ANX_SYNTHETIC_KEY));
    await page.getByText('手机和电脑下次同步', { exact: false }).first().waitFor();
  };
  await page.goto(origin);
  await page.locator('input[type=password]').fill(process.env.ANX_SYNTHETIC_PW);
  await page.locator('button[type=submit]').click();
  await page.locator('form input[type=password]').waitFor({ state: 'detached' });
  await ai('providers');
  await button('新增供应商').click();
  await field('供应商名称').fill('云库 · 试读');
  await field('模型接口地址').fill('http://' + host + ':' + gateway + '/v1');
  await field('默认模型').fill('reader');
  await page.getByLabel(/其他模型（每行一个）/).fill([...models, 'recognize'].join('\n'));
  await page.getByText('按模型调整协议与上下文', { exact: true }).click();
  for (const model of models) await field(model + ' 的协议').selectOption('responses');
  await field('模型密钥').fill(process.env.ANX_SYNTHETIC_KEY);
  await save();
  await ai('models');
  await field('文字识别模型').selectOption({ label: 'recognize' });
  await field('对话推理强度').selectOption('medium');
  const tasks = ['书内搜索', '联网搜索', '智能追问', '自动记忆', '会话压缩'];
  const modelField = (i) => field(tasks[i] + (i < 2 ? '执行方式' : '默认模型'));
  const modelLabel = (i) => (i < 2 ? '指定子代理 · ' : '') + models[i];
  const efforts = ['low', 'medium', 'high', 'medium', 'low'];
  for (const [i, task] of tasks.entries()) {
    if (i < 2) assert.equal(await modelField(i).locator('option:checked').innerText(), '主模型直接查');
    await modelField(i).selectOption({ label: modelLabel(i) });
    await field(task + '推理强度').selectOption(efforts[i]);
  }
  await save();
  await ai('providers');
  await field('默认模型').waitFor();
  assert.equal(await field('默认模型').inputValue(), 'reader');
  assert.equal(await field('模型密钥').inputValue(), '');
  await ai('models');
  for (const [i, task] of tasks.entries()) {
    assert.equal(await modelField(i).locator('option:checked').innerText(), modelLabel(i));
    assert.equal(await field(task + '推理强度').inputValue(), efforts[i]);
  }
  await modelField(0).evaluate((s) => s.scrollIntoView({ block: 'start' }));
  await page.evaluate(() => document.fonts.ready);
  if (out) {
    await mkdir(out, { recursive: true });
    await page.screenshot({
      path: join(out, (process.env.ANX_SYNTHETIC_DEVICE || 'web') + '-saved-choices.png'),
    });
  }
  assert.deepEqual(errors, []);
  assert.equal(sent.filter((s) => s.endsWith('/api/services/config')).length, 2);
  assert(!sent.some((s) => s.includes('/api/ai/') || s.includes('/api/services/model/')));
  console.log(
    'PASS signed-in browser saved chat, OCR and five shared task defaults with per-model Responses and individual efforts. No model request. Reload kept the selections without disclosing the key.',
  );
} finally {
  await browser?.close();
  await dev?.close();
  await rm(tmp, { recursive: true, force: true });
}

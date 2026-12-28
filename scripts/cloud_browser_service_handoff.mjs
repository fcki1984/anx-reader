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
const errors = [], sent = [];
let dev, browser, page;
try {
  dev = await createServer({
    root: resolve('web_client'), cacheDir: join(tmp, 'vite'), logLevel: 'error',
    server: { host, port: 0, watch: null, hmr: false,
      proxy: { '/api': { target: 'http://' + host + ':' + port } } },
  });
  await dev.listen();
  const origin = 'http://' + host + ':' + dev.httpServer.address().port;
  browser = await (kit ? webkit : chromium).launch({ executablePath: process.env.CHROME,
    ...(kit ? {} : {args:['--disable-gpu','--no-sandbox','--host-resolver-rules=MAP * ~NOTFOUND, EXCLUDE 127.0.0.1']}) });
  console.log(kit ? 'WebKit' : 'Chromium', browser.version());
  page = await browser.newPage({ viewport: { width: 1360, height: 900 }, locale: 'zh-CN' });
  page.setDefaultTimeout(16000);
  page.on('pageerror', (e) => errors.push(e.message));
  await page.route('**/*', (route) => {
    const request = route.request(), url = new URL(request.url());
    if (url.origin !== origin) return route.abort();
    if (url.pathname.startsWith('/api/') && !['GET','HEAD'].includes(request.method())) {
      sent.push(request.method() + ' ' + url.pathname);
    }
    return route.continue();
  });
  const button = (name) => page.getByRole('button', { name, exact: true });
  const field = (name) => page.getByLabel(name, { exact: true });
  const ai = () => page.getByRole('group', {name:'设置分类'}).getByRole('button', {name:'AI', exact:true}).click();
  await page.goto(origin);
  await page.locator('input[type=password]').fill(process.env.ANX_SYNTHETIC_PW);
  await page.locator('button[type=submit]').click();
  await page.locator('input[type=file]').first().waitFor({ state: 'attached' });
  await page.goto(origin + '/settings');
  await ai();
  await button('新增供应商').click();
  await field('供应商名称').fill('云库 · 试读');
  await field('模型接口地址').fill('http://' + host + ':' + gateway + '/v1');
  await field('默认模型').fill('reader');
  await page.getByLabel(/其他模型（每行一个）/).fill('quick\nrecognize');
  await field('模型密钥').fill(process.env.ANX_SYNTHETIC_KEY);
  await field('文字识别模型').selectOption({label:'云库 · 试读 · recognize'});
  await field('对话推理强度').selectOption('medium');
  const recommendations = page.locator('summary').filter({hasText:'为其他设备推荐常用模型'});
  const tasks = ['书内检索子代理','联网搜索子代理','智能追问','自动记忆','会话压缩'];
  await recommendations.click();
  for (const task of tasks) {
    await field(task+'推荐模型').selectOption({label:'云库 · 试读 · quick'});
    if (!task.endsWith('子代理')) await field(task+'推荐推理强度').selectOption('low');
  }
  const response = page.waitForResponse((r) =>
    r.request().method()==='PUT' && r.url().endsWith('/api/services/config'));
  await page.getByTestId('settings-save-ai-btn').click();
  const saved = await response;
  assert.equal(saved.status(), 200);
  assert(!(await saved.text()).includes(process.env.ANX_SYNTHETIC_KEY));
  await page.getByText('手机和电脑下次同步', {exact:false}).waitFor();
  await page.reload();
  await ai();
  await field('默认模型').waitFor();
  assert.equal(await field('默认模型').inputValue(), 'reader');
  assert.equal(await field('模型密钥').inputValue(), '');
  await recommendations.click();
  for (const task of tasks) {
    assert.match(await field(task+'推荐模型').locator('option:checked').innerText(),/quick/);
    if (!task.endsWith('子代理')) assert.equal(await field(task+'推荐推理强度').inputValue(),'low');
  }
  await recommendations.evaluate((s) => s.scrollIntoView({block:'start'}));
  await page.evaluate(() => document.fonts.ready);
  if (out) {
    await mkdir(out,{recursive:true});
    await page.screenshot({path:join(out,'saved-choices.png')});
  }
  assert.deepEqual(errors,[]);
  assert.equal(sent.filter((s)=>s.endsWith('/api/services/config')).length,1);
  assert(!sent.some((s)=>s.includes('/api/ai/')||s.includes('/api/services/model/')));
  console.log('PASS signed-in browser saved chat, OCR and five recommendations. No model request. Reload kept the selections without disclosing the key.');
} finally {
  await browser?.close();
  await dev?.close();
  await rm(tmp,{recursive:true,force:true});
}

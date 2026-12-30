// Invoked only by server/test/shared_display_test.dart with an ephemeral loopback hub.
import { createServer } from '../web_client/node_modules/vite/dist/node/index.js';
import assert from 'node:assert/strict';
import { resolve } from 'node:path';
const { chromium, webkit } = await import(process.env.PLAYWRIGHT || 'playwright-core');
const port = Number(process.env.ANX_SYNTHETIC_PORT);
assert(Number.isInteger(port) && port > 0 && port < 65536);
const book = process.env.ANX_SYNTHETIC_BOOK;
const password = process.env.ANX_SYNTHETIC_PASSWORD;
assert(password);
const dev = await createServer({
  root: resolve('../web_client'),
  server: { host: '127.0.0.1', port: 0, hmr: false, watch: null,
    proxy: { '/api': { target: 'http://127.0.0.1:' + port } } },
  logLevel: 'error',
});
let browser;
try {
  await dev.listen();
  const origin = 'http://127.0.0.1:' + dev.httpServer.address().port;
  const kit = process.env.ENGINE === 'webkit';
  browser = await (kit ? webkit : chromium).launch({ executablePath: process.env.CHROME,
    ...(kit ? {} : {args: ['--disable-gpu', '--no-sandbox', '--host-resolver-rules=MAP * ~NOTFOUND, EXCLUDE 127.0.0.1']}) });
  console.log(kit ? 'WebKit' : 'Chromium', browser.version());
  const errors = [], writes = [];
  async function open(path, width = 1280) {
    const page = await browser.newPage({ viewport: { width, height: 860 }, locale: 'zh-CN' });
    page.setDefaultTimeout(10000);
    page.on('pageerror', (e) => errors.push(e.message));
    // Each browser needs its own real visit for device-bound cloud settings.
    const logged = await page.request.post(origin + '/api/auth/login', {
      headers: { Origin: origin, 'X-Anx-Client': 'web' },
      data: { password, mode: 'web' },
    });
    assert.equal(logged.status(), 200);
    await page.route('**/*', (route) => {
      const req = route.request(), url = new URL(req.url());
      if (url.origin !== origin) return route.abort();
      if (!url.pathname.startsWith('/api/')) return route.continue();
      if (req.method() === 'POST' && /\/(conflicts|resolve)$/.test(url.pathname))
        writes.push(url.pathname);
      return route.continue();
    });
    await page.goto(origin + path);
    return page;
  }
  async function review(page, group) {
    await page.getByRole('button', { name: '核对' + group + '设置' }).click();
    const modal = page.getByRole('dialog', { name: '核对' + group + '设置' });
    await modal.getByText('使用版本 2').waitFor();
    assert.equal(await modal.locator('pre').count(), 2);
    return modal;
  }
  const phone = await open('/', 390);
  const a = await review(phone, '书架');
  await phone.keyboard.press('Escape');
  await a.waitFor({ state: 'hidden' });
  assert.equal(writes.length, 0);
  const desktop = await open('/settings');
  await desktop.getByRole('button', { name: '外观', exact: true }).click();
  const b = await review(desktop, '书架');
  await review(phone, '书架');
  // Simulate another writer during review. Hold the stale POST until its
  // rival finishes, independent of EventSource refresh timing.
  let release;
  const wait = new Promise((done) => { release = done; });
  let started;
  const active = new Promise((done) => { started = done; });
  await desktop.route('**/api/preferences/shelf/conflicts', async (route) => {
    if (route.request().method() === 'POST') { started(); await wait; }
    await route.fallback();
  });
  const stale = desktop.waitForResponse((response) =>
    response.request().method() === 'POST' && response.url().endsWith('/shelf/conflicts'));
  await b.getByText('使用版本 2').click();
  await active;
  await a.getByText('使用版本 1').click();
  await a.waitFor({ state: 'hidden' });
  release();
  assert.equal((await stale).status(), 409);
  await b.waitFor({ state: 'hidden' });
  console.log('PASS shelf + settings, close without write, two browser profiles, losing resolution returns 409');
  await phone.goto(origin + '/notes');
  const notes = await review(phone, '笔记');
  await notes.getByText('使用版本 2').click();
  await notes.waitFor({ state: 'hidden' });
  await desktop.getByRole('button', { name: '高级', exact: true }).click();
  await desktop.getByRole('button', { name: '替换规则', exact: true }).click();
  await desktop.getByText('核对规则版本', { exact: true }).click();
  await desktop.getByText('使用版本 1', { exact: true }).click();
  await desktop.getByText('核对规则版本', { exact: true }).waitFor({ state: 'hidden' });
  console.log('PASS notes on a narrow screen and replacement rule from Advanced settings');
  await desktop.goto(origin + '/read/' + encodeURIComponent(book));
  await desktop.getByTitle('阅读设置', { exact: true }).click();
  const perBook = await review(desktop, '本书');
  await perBook.getByText('使用版本 2').click();
  await perBook.waitFor({ state: 'hidden' });
  assert.deepEqual(errors, []);
  assert.equal(writes.length, 5);
  console.log('PASS in-reader per-book conflict, no page errors');
  await phone.goto(origin + '/ai?manage=skills');
  const side = phone.locator('.anx-settings');
  async function pick(label, value, cancel = false) {
    const summary = side.getByText('核对' + label + '版本', { exact: true });
    await summary.click();
    const panel = side.locator('details[open]').filter({ hasText: '核对' + label + '版本' });
    const versions = panel.locator(':scope > div');
    assert.equal(await versions.count(), 2);
    const use = versions.filter({ hasText: value }).getByRole('button');
    if (cancel) {
      phone.once('dialog', (dialog) => dialog.dismiss());
      await use.click();
      assert.equal(writes.length, 5);
      assert.equal(await summary.isVisible(), true);
    }
    phone.once('dialog', (dialog) => dialog.accept());
    await use.click();
    await summary.waitFor({ state: 'hidden' });
  }
  await pick('技能', '内容甲', true);
  const enabled = side.getByLabel('在当前云库启用技能 合成甲');
  await enabled.waitFor();
  assert.equal(await enabled.isChecked(), false);
  await phone.goto(origin + '/settings?section=ai&item=roles');
  await pick('角色', '内容乙');
  await side.getByText('内容乙', { exact: true }).waitFor();
  await phone.goto(origin + '/settings?section=ai&item=memory');
  await pick('记忆', '已删除');
  assert.equal(await phone.getByText('阅读偏好甲').count(), 0);
  await phone.goto(origin + '/settings?section=ai&item=manageSkills');
  await phone.reload();
  await phone.getByLabel('在当前云库启用技能 合成甲').waitFor();
  assert.deepEqual(errors, []);
  assert.equal(writes.length, 8);
  console.log('PASS conflict cancellation, reviewed skills remain disabled, role selection and keeping a deletion survive refresh');
} finally {
  await browser?.close();
  await dev.close();
}

// Run only with the disposable server and Web session in hot_backups_test.dart.
import assert from 'node:assert/strict';
import { mkdtemp, rm } from 'node:fs/promises';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { fileURLToPath } from 'node:url';
import { createServer } from '../web_client/node_modules/vite/dist/node/index.js';

const { chromium, webkit } = await import(process.env.PLAYWRIGHT);
const target = process.env.ANX_MAINTENANCE_ORIGIN;
assert.match(target, /^http:\/\/127\.0\.0\.1:\d+$/);
assert.ok(process.env.ANX_MAINTENANCE_SESSION);
const cacheDir = await mkdtemp(join(tmpdir(), 'anx-maintenance-'));
const errors = [];
let vite, browser, page;
try {
  vite = await createServer({
    root: fileURLToPath(new URL('../web_client/', import.meta.url)),
    cacheDir,
    logLevel: 'error',
    server: { host: '127.0.0.1', port: 0, proxy: { '/api': { target } }, hmr: false, watch: null },
  });
  await vite.listen();
  const origin = new URL(vite.resolvedUrls.local[0]).origin;
  browser = process.env.WEBKIT
    ? await webkit.launch({ executablePath: process.env.WEBKIT })
    : await chromium.launch({
        executablePath: process.env.CHROME,
        args: [
          '--disable-background-networking',
          '--no-sandbox',
          '--host-resolver-rules=MAP * ~NOTFOUND, EXCLUDE 127.0.0.1',
        ],
      });
  console.log(browser.browserType().name(), browser.version());
  page = await browser.newPage({
    viewport: { width: 320, height: 760 },
    timezoneId: 'Asia/Shanghai',
    serviceWorkers: 'block',
  });
  await page.context().addCookies([
    {
      name: 'anx_session',
      value: process.env.ANX_MAINTENANCE_SESSION,
      url: origin + '/',
      httpOnly: true,
    },
  ]);
  page.setDefaultTimeout(12500);
  const deletes = [];
  page.on('pageerror', (e) => errors.push(e.message));
  await page.route('**/*', (route) => {
    const request = route.request();
    const url = new URL(request.url());
    if (url.origin !== origin && !['data:', 'blob:'].includes(url.protocol)) {
      errors.push('Off-site request');
      return route.abort();
    }
    if (/^\/api\/admin\/(logs|backups)/.test(url.pathname) && !request.headers()['x-anx-device'])
      errors.push('Missing Web device on ' + url.pathname);
    if (request.method() === 'DELETE') deletes.push(url.pathname);
    return route.continue();
  });
  const button = (name) => page.getByRole('button', { name, exact: true });
  const text = (value) => page.getByText(value, { exact: true });
  const check = (name) => page.getByRole('checkbox', { name, exact: true });
  const shot = async (label) => {
    const tooWide = await page.evaluate(() =>
      [...document.querySelectorAll('.anx-settings, [data-settings-content], .anx-settings .anx-panel')]
        .filter((node) => node.clientWidth > 0 && node.scrollWidth > node.clientWidth + 1)
        .map((node) => node.className),
    );
    assert.deepEqual(tooWide, [], label);
    if (process.env.EVIDENCE) await page.screenshot({ path: join(process.env.EVIDENCE, label + '.png') });
  };
  const dialog = async (action, accept) => {
    const pending = page.waitForEvent('dialog');
    const click = action.click();
    const confirm = await pending;
    const message = confirm.message();
    if (accept) await confirm.accept();
    else await confirm.dismiss();
    await click;
    return message;
  };
  await page.goto(origin + '/settings');
  const nav = page.getByRole('navigation', { name: '设置分类' });
  await nav.waitFor();
  assert.equal(await nav.getByRole('button', { name: '扫描导入' }).count(), 0);
  await button('高级').click();
  await button('扫描导入').waitFor();
  await shot('advanced-320');
  await button('扫描导入').click();
  await button('扫描文件夹').click();
  await page.getByRole('checkbox', { name: /云库维护样书.txt/ }).check();
  await button('导入所选 1 本').click();
  await text('已导入「书籍」').waitFor();
  await shot('scan-320');
  await page.goto(origin + '/settings?section=scan');
  await button('扫描文件夹').waitFor();
  await button('返回高级').click();
  await button('日志').waitFor();
  await button('返回设置').click();
  console.log('PASS Advanced scan import, legacy scan bookmark and parent links');
  await button('存储').click();
  const names = page.getByRole('region', { name: '数据库备份' }).getByRole('listitem');
  const daily = check('每日定时备份');
  await daily.waitFor();
  assert.equal(await daily.isChecked(), false);
  assert.equal(await names.count(), 1);
  assert.match(await names.first().innerText(), /旧版热备份/);
  await button('立即备份数据库').click();
  await names.filter({ hasText: '手动备份' }).waitFor();
  assert.equal(await names.count(), 2);
  await daily.check();
  const max = page.getByLabel('最大定时备份数量');
  await max.fill('0');
  assert(await button('保存定时设置').isDisabled());
  await max.fill('3');
  const time = page.getByLabel('每日备份时间');
  const chosen = await page.evaluate(() =>
    new Date(Date.now() + (8 + 4) * 3600000).toISOString().slice(11, 16),
  );
  await time.fill(chosen);
  await button('保存定时设置').click();
  await page.getByText(/下次备份.*UTC\+08:00/).waitFor();
  await page.reload();
  await max.waitFor();
  assert.equal(await max.inputValue(), '3');
  assert.equal(await time.inputValue(), chosen);
  await shot('backups-320');
  await names.last().scrollIntoViewIfNeeded();
  await shot('backup-files-320');
  const del = names.filter({ hasText: '手动备份' }).getByRole('button');
  assert.match(await dialog(del, false), /删除这份手动备份/);
  assert.deepEqual(deletes, []);
  await dialog(del, true);
  await del.waitFor({ state: 'detached' });
  assert.equal(await names.count(), 1);
  assert.match(await names.first().innerText(), /旧版热备份/);
  await page.setViewportSize({ width: 1080, height: 860 });
  await shot('backups-desktop');
  await daily.uncheck();
  await button('保存定时设置').click();
  await page.getByText(/定时设置已保存.*当前仅手动/).waitFor();
  console.log(
    'PASS list legacy, create, validate, schedule with saved offset, reload, cancel, single delete and disable',
  );
  await button('高级').click();
  await button('日志').click();
  const logging = page.getByLabel('记录级别');
  const capacity = page.getByLabel('总容量（MB）');
  const entries = page.getByRole('region', { name: '云库运行日志' }).getByRole('listitem');
  const events = page.locator('.log-event');
  const selectLevel = async (label) => {
    await logging.selectOption(label);
    await page.waitForFunction(
      (value) =>
        document.querySelector('[aria-label="记录级别"]')?.value === value &&
        !document.querySelector('[aria-label="记录级别"]').disabled,
      label,
    );
  };
  await entries.first().waitFor();
  assert.equal(await logging.inputValue(), 'INFO');
  assert.equal(await capacity.inputValue(), '10');
  assert(!(await entries.allInnerTexts()).join('').includes('云库维护样书'));
  await button('刷新日志').click();
  await events.filter({ hasText: '联网搜索' }).click();
  await page.getByText(/暂时限流/).waitFor();
  await text('643 ms').waitFor();
  await shot('logs-desktop');
  await button('同一轮会话记录').click();
  await events.nth(1).waitFor();
  assert.match(await events.first().innerText(), /联网搜索/);
  assert.match(await events.last().innerText(), /AI 会话/);
  assert.equal(await events.count(), 2);
  await button('返回日志').click();
  await selectLevel('WARNING');
  await events.filter({ hasText: 'WARNING' }).first().waitFor();
  assert(!(await events.allInnerTexts()).some((row) => /INFO|DEBUG/.test(row)));
  await selectLevel('ERROR');
  assert((await events.allInnerTexts()).every((row) => row.includes('ERROR')));
  await selectLevel('DEBUG');
  await events.filter({ hasText: 'DEBUG' }).first().waitFor();
  await selectLevel('OFF');
  await text('已停止写入，仍可查看全部历史日志').waitFor();
  await capacity.fill('3');
  await capacity.press('Enter');
  await page.getByText(/\/ 3 MB/).waitFor();
  const before = await entries.count();
  assert(before > 0);
  await page.reload();
  await logging.waitFor();
  assert.equal(await logging.inputValue(), 'OFF');
  assert.equal(await capacity.inputValue(), '3');
  assert.equal(await entries.count(), before);
  await page.setViewportSize({ width: 320, height: 760 });
  await events.filter({ hasText: '联网搜索' }).click();
  await page.getByText(/暂时限流/).waitFor();
  await shot('logs-320');
  await button('清空日志').click();
  await button('取消').click();
  assert.equal(deletes.length, 1);
  await button('清空日志').click();
  await button('确认清空').click();
  await text('已清空运行日志。').waitFor();
  assert.deepEqual(deletes.slice(1), ['/api/admin/logs']);
  assert.equal(await logging.inputValue(), 'OFF');
  await button('刷新日志').click();
  await selectLevel('INFO');
  await text('记录和显示 INFO、WARNING、ERROR').waitFor();
  assert.deepEqual(errors, []);
  console.log('PASS logs privacy, trace, levels, capacity, persisted OFF, clear confirmation and resume');
} catch (error) {
  console.error(
    (
      await page
        ?.locator('body')
        .innerText()
        .catch(() => '')
    )?.slice(-1400),
  );
  throw error;
} finally {
  await browser?.close();
  await vite?.close();
  await rm(cacheDir, { recursive: true, force: true });
}

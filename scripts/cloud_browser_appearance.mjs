// Use CHECK_APPEARANCE=1 with cloud_browser_assistance.mjs. Only synthetic material.
import assert from 'node:assert/strict';
import { makeEpub } from './cloud_browser_epub_fixture.mjs';

export async function checkAppearance({
  page,
  tab,
  button,
  read,
  headers,
  address,
  patch,
  wait,
  snap,
  width,
}) {
  const box = (name) => page.getByRole('checkbox', { name, exact: true });
  const byName = (name) => page.getByLabel(name, { exact: true });
  const token = (name) =>
    page.evaluate(
      (n) =>
        document.documentElement.style
          .getPropertyValue('--anx-' + n)
          .trim()
          .toLowerCase(),
      name,
    );
  const remote = async (group, field) => (await read('preferences/values/' + group)).values[field];
  const checked = async (label, value) => await wait(async () => (await box(label).isChecked()) === value);
  const checkHelp = async (screen) => {
    await width(screen);
    await button('帮助与关于').first().click();
    const dialog = page.getByRole('dialog', { name: '帮助与关于' });
    await dialog.getByText('网页版 · 云库 2.1.4', { exact: true }).waitFor();
    await dialog.getByText('断网后怎样继续').click();
    await dialog.getByText(/重新连接后读取云端最新内容/).waitFor();
    await dialog.getByText('授权与隐私', { exact: true }).click();
    await dialog.getByText(/共享电脑请退出/).waitFor();
    await page.keyboard.press('Control+k');
    assert.equal(await page.locator('dialog[open]').count(), 1);
    await snap('help-' + screen);
    if (screen > 600) await page.keyboard.press('Escape');
    else await button('关闭帮助').click();
    await dialog.waitFor({ state: 'hidden' });
  };
  await checkHelp(1180);
  await tab('设置');
  await button('外观').click();
  await checkHelp(320);
  await page.getByText('自定义主题色', { exact: true }).click();
  const field = byName('选择主题色');
  await field.evaluate((input) => {
    Object.getOwnPropertyDescriptor(HTMLInputElement.prototype, 'value').set.call(input, '#214265');
    input.dispatchEvent(new Event('input', { bubbles: true }));
    input.dispatchEvent(new Event('change', { bubbles: true }));
  });
  assert.equal(await remote('appearance', 'themeColor'), undefined);
  await snap('preview-320');
  await button('应用主题色').click();
  await wait(async () => (await remote('appearance', 'themeColor')) === 4280369765);
  await wait(async () => (await token('primary')) === '#37618e');
  await width(390);
  await button('深色').click();
  await wait(async () => (await token('primary')) === '#a1c9fd');
  await box('纯黑 OLED 深色模式').check();
  await wait(async () => (await token('surface')) === '#000000');
  await snap('oled-390');
  await box('墨水屏 E-Ink 模式').check();
  await wait(async () => (await token('surface')) === '#ffffff' && (await token('primary')) === '#000000');
  await box('选文操作标签').uncheck();
  await wait(async () => (await remote('appearance', 'eInkMode')) === true);
  await wait(async () => (await remote('appearance', 'showActionLabels')) === false);
  assert.equal(await remote('shelf', 'showActionLabels'), undefined);
  await page.reload();
  await checked('选文操作标签', false);
  await checked('墨水屏 E-Ink 模式', true);
  await box('墨水屏 E-Ink 模式').uncheck();
  await wait(async () => (await token('primary')) === '#a1c9fd');
  await width(1180);
  await snap('custom-1180');
  await box('开书动画').uncheck();
  await wait(async () => (await remote('shelf', 'openBookAnimation')) === false);
  await patch('shelf', { openBookAnimation: true });
  await checked('开书动画', true);
  await patch('appearance', { themeMode: 'light', themeColor: 4294769386 });
  await wait(async () => (await token('primary')) === '#5c631c');
  console.log('PASS library preference roundtrip and selection labels shared across browsers');
  const epub = await fetch(address + '/api/books/import', {
    method: 'POST',
    headers: { ...headers, 'x-filename': 'sample.epub' },
    body: makeEpub('海上明月'),
  });
  assert(epub.ok);
  const epubKey = (await epub.json()).bookKey;
  async function checkBook(animate) {
    await tab('书架');
    await page
      .getByRole('button', { name: /^打开(Progress|sample)/ })
      .first()
      .click();
    await page.waitForURL(/read\//);
    await page.locator('iframe').first().waitFor();
    assert.equal(await page.locator('.anx-opening').count(), animate ? 1 : 0);
    if (animate)
      assert.equal(
        await page.locator('.anx-opening').evaluate((e) => getComputedStyle(e).animationName),
        'anx-reader-appear',
      );
    await snap('open-' + (animate ? 'on' : 'off'));
    await page.reload();
    await page.locator('iframe').first().waitFor();
    assert.equal(await page.locator('.anx-opening').count(), 0);
    await page.goBack();
    await tab('设置');
    await button('外观').click();
  }
  assert(epubKey);
  await checkBook(true);
  await box('减少动画').check();
  await checkBook(false);
  await checked('减少动画', true);
  await box('减少动画').uncheck();
  await box('开书动画').uncheck();
  await wait(async () => (await remote('shelf', 'openBookAnimation')) === false);
  await checkBook(false);
}

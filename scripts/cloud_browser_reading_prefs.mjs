// READER_PREFS=1 node scripts/cloud_browser_epub_reference.mjs
import { pinPdfToolbar } from './cloud_browser_pdf_tools.mjs';
import assert from 'node:assert/strict';
import { setTimeout as delay } from 'node:timers/promises';

export const nativeSettings = () => ({
  annotationType: 'underline',
  annotationColor: 'FFD700',
  autoAdjustReadingTheme: false,
  pageTurnStyle: 'slide',
  pageCurlEnabled: true,
  pageTurnMode: 'custom',
  pageTurningType: 1,
  swapPageTurnArea: true,
  customPageTurnConfig: '1,0,2,1,3,2,2,0,1',
  readTheme: JSON.stringify({
    paper: 'clay',
    backgroundColor: 'ff2b1c19',
    textColor: 'ffeedddd',
    backgroundImagePath: '',
  }),
  bgimg: JSON.stringify({
    type: 'assets',
    path: 'paper_clay.jpg',
    nightPath: 'paper_clay_night.jpg',
    selectedMode: 'night',
    alignment: 'right',
    opacity: 0.8,
    blur: 0,
  }),
  readingInfo: JSON.stringify({
    header: {
      left: 'chapterTitle',
      center: 'time',
      right: 'bookProgress',
      fontSize: 14,
      verticalMargin: 8,
      leftMargin: 23,
      rightMargin: 27,
    },
    footer: {
      left: 'none',
      center: 'chapterProgress',
      right: 'none',
      fontSize: 12,
      verticalMargin: 4,
      leftMargin: 20,
      rightMargin: 20,
    },
  }),
});

export async function check({
  page,
  click,
  ready,
  choose,
  cfi,
  shot,
  notes,
  writes,
  patches,
  values,
  origin,
  width,
}) {
  const button = (name) => page.getByRole('button', { name, exact: true });
  const label = (name) => page.getByLabel(name, { exact: true });
  const frame = page.locator('iframe').first();
  const header = page.locator('[data-reading-info=header]').first();
  const footer = page.locator('[data-reading-info=footer]').first();
  const select = async (index = 0) => {
    await page
      .locator('iframe')
      .nth(index)
      .evaluate((f) => {
        const w = f.contentWindow,
          view = w.reader.view;
        const { doc, index } = view.renderer.getContents()[0];
        const range = doc.createRange();
        range.setStart(doc.querySelector('p').firstChild, 3);
        range.setEnd(doc.querySelector('p').firstChild, 10);
        w.flutter_inappwebview.callHandler('onSelectionEnd', {
          text: range.toString(),
          cfi: view.getCFI(index, range),
          bottom: 0.28,
        });
      });
  };
  const palette = async () => {
    await button('更多').click();
    await button('标记样式').click();
  };
  const waitPatch = async (action, expected) => {
    const count = patches.length;
    const original = Object.fromEntries(
      ['readStyle', 'readingInfo', 'readingRules', 'bgimg']
        .filter((name) => name in expected)
        .map((name) => [name, values[name] ?? null]),
    );
    await action();
    for (let i = 0; i < 60 && count === patches.length; i++) await delay(50);
    assert.deepEqual(patches.slice(count), [
      Object.keys(original).length ? { ...expected, _readingBase: original } : expected,
    ]);
    await delay(200);
  };
  const paper = () => page.locator('[data-epub-reader]').evaluate((el) => getComputedStyle(el).backgroundColor);
  const tap = async (x, y, i = 0) =>
    page
      .locator('iframe')
      .nth(i)
      .evaluate((f, xy) => f.contentWindow.flutter_inappwebview.callHandler('onClick', xy), { x, y });
  await header.waitFor();
  await page.waitForFunction(() =>
    document.querySelector('iframe').contentWindow.reader.view.renderer.hasAttribute('curl'),
  );
  const checkInfo = await header.evaluate((el) => [
    el.style.fontSize,
    el.style.left,
    el.style.top,
    ...Array.from(el.children, (c) => c.innerText),
  ]);
  assert.deepEqual(checkInfo.slice(0, 3), ['14px', '23px', '8px']);
  assert.match(checkInfo[3], /海上见闻|First/);
  assert.match(checkInfo[4], /^\d\d:\d\d$/);
  assert.match(checkInfo[5], /^\d+\.\d+%$/);
  assert.match(await footer.innerText(), /\d+\/\d+/);
  const dark = await paper();
  assert.equal(dark, 'rgb(43, 28, 25)');
  const before = await cfi(0);
  await tap(0.5, 0.2);
  await delay(1650);
  assert.equal(await cfi(0), before);
  assert.deepEqual(patches, []);
  assert.deepEqual(writes, []);
  await shot('native');
  console.log(
    'PASS native six fields, fixed night in a light app, curl attribute, info slots and ignored tap, no initial writes',
  );
  await click('排版与主题');
  await waitPatch(() => button('平移').click(), { pageTurnStyle: 'slide', pageCurlEnabled: false });
  assert.equal(await frame.evaluate((f) => f.contentWindow.reader.view.renderer.hasAttribute('curl')), false);
  await waitPatch(() => label('日夜用纸').selectOption('auto'), { autoAdjustReadingTheme: true });
  assert.equal(await paper(), 'rgb(250, 238, 229)');
  await page.emulateMedia({ colorScheme: 'dark' });
  await page.waitForFunction(() => document.documentElement.dataset.theme === 'dark');
  await delay(450);
  assert.equal(await paper(), dark);
  await page.getByText('页眉与页脚', { exact: true }).click();
  const info = JSON.parse(values.readingInfo);
  info.header.center = 'none';
  await waitPatch(() => label('页眉中间').selectOption('none'), { readingInfo: JSON.stringify(info) });
  assert.equal(await header.locator('span').nth(1).innerText(), '');
  await shot('header');
  await button('关闭排版').click();
  await select();
  await palette();
  const selected = page.getByTitle('划线 · 当前颜色');
  assert.equal(await selected.getAttribute('aria-pressed'), 'true');
  await shot('selection');
  await selected.click();
  await delay(650);
  assert(notes.some((n) => n.type === 'underline' && n.color === 'FFD700'));
  assert.equal(patches.length, 3);
  assert.deepEqual(writes, []);
  await choose(true);
  await select(1);
  await palette();
  await waitPatch(() => click('切换参考标注方式'), { annotationType: 'highlight' });
  await waitPatch(() => click('参考高亮 · 暖阳黄'), { annotationColor: 'FFEB3B' });
  await click('结束并排阅读');
  await delay(950);
  assert.deepEqual(writes, []);
  await page.reload();
  await ready(0);
  assert.equal(await header.locator('span').nth(1).innerText(), '');
  await select();
  await palette();
  assert.equal(await page.getByTitle('高亮 · 暖阳黄').getAttribute('aria-pressed'), 'true');
  await frame.evaluate((f) => f.contentWindow.flutter_inappwebview.callHandler('onSelectionCleared'));
  await delay(350);
  assert.equal(patches.length, 5);
  assert.deepEqual(writes, []);
  console.log(
    'PASS explicit style changes only, header reopens, shared reference annotation defaults, resizing and system theme do not write progress',
  );
  const current = await cfi(0);
  await tap(0.12, 0.2);
  await delay(350);
  assert.equal(await cfi(0), current, 'custom native tap regions are passive');
  await click('下一页 (←)');
  await page.waitForFunction(
    (cfi) => document.querySelector('iframe').contentWindow.reader.view.lastLocation.cfi !== cfi,
    current,
  );
  await delay(1850);
  assert.equal(writes.length, 1);
  await click('排版与主题');
  assert.equal(await page.getByText('点击翻页区域', { exact: true }).count(), 0);
  await waitPatch(() => label('交换左右翻页方向').uncheck(), { swapPageTurnArea: false });
  await shot('direction');
  await waitPatch(() => label('交换左右翻页方向').check(), { swapPageTurnArea: true });
  assert.equal(values.customPageTurnConfig, nativeSettings().customPageTurnConfig);
  assert.equal(values.pageTurnMode, 'custom');
  await button('关闭排版').click();
  const old = await cfi(0);
  await tap(0.025, 0.45);
  await delay(350);
  assert.equal(await cfi(0), old);
  await click('下一页 (←)');
  await page.waitForFunction(
    (cfi) => document.querySelector('iframe').contentWindow.reader.view.lastLocation.cfi !== cfi,
    old,
  );
  await delay(1750);
  assert.equal(writes.length, 2);
  console.log(
    'PASS native zones ignored and preserved, swapped explicit arrows, one write per page',
  );
  await page.goto(origin + '/read/pdf');
  await page.locator('[data-pdf-page="1"] canvas').waitFor();
  await pinPdfToolbar(page);
  const pdfTap = async (x) => {
    const viewport = await page.locator('[data-pdf-viewport]').boundingBox();
    await page.mouse.click(viewport.x + viewport.width * x, viewport.y + viewport.height * 0.52);
  };
  await delay(950);
  const beforePdf = writes.length;
  await pdfTap(0.5);
  await pdfTap(0.12);
  await pdfTap(Math.min(0.05, 32 / width));
  await delay(800);
  assert.equal(writes.length, beforePdf);
  assert(await page.locator('[data-pdf-page="1"] canvas').isVisible());
  await pinPdfToolbar(page);
  assert(await page.getByTitle('返回书架').isVisible());
  await page.getByTitle('下一页', { exact: true }).click();
  await page.locator('[data-pdf-page="2"] canvas').waitFor();
  await page
    .locator('[data-pdf-offset]')
    .filter({ hasText: '海上明月海上明月' })
    .evaluate((el) => {
      const range = document.createRange();
      range.setStart(el.firstChild, 0);
      range.setEnd(el.firstChild, 4);
      getSelection().removeAllRanges();
      getSelection().addRange(range);
      el.dispatchEvent(new MouseEvent('mouseup', { bubbles: true }));
    });
  await palette();
  assert.equal(await page.getByTitle('高亮 · 暖阳黄').getAttribute('aria-pressed'), 'true');
  await shot('pdf');
  await waitPatch(() => click('高亮 · 嫩芽绿'), { annotationColor: '81C784' });
  assert(notes.some((n) => n.bookKey === 'pdf' && n.color === '81C784'));
  await delay(750);
  assert.equal(writes.length, 3);
  assert.equal(patches.length, 8);
  console.log(
    'PASS PDF ignored old tap maps and retained annotation defaults without an extra progress update',
  );
  const app = JSON.stringify({
    paper: 'app',
    backgroundColor: 'ff2b1c19',
    textColor: 'ffeedddd',
    backgroundImagePath: '',
  });
  Object.assign(values, { readTheme: app, autoAdjustReadingTheme: false });
  await page.goto(origin + '/read/main');
  await ready(0);
  const cssColor = () =>
    page.evaluate(() =>
      getComputedStyle(document.documentElement).getPropertyValue('--anx-paper').trim().toLowerCase(),
    );
  const darkHex = await cssColor();
  assert.notEqual(darkHex, '#15231e');
  const rgb = (hex) =>
    'rgb(' +
    hex
      .slice(1)
      .match(/../g)
      .map((c) => Number.parseInt(c, 16))
      .join(', ') +
    ')';
  assert.equal(await paper(), rgb(darkHex));
  await page.emulateMedia({ colorScheme: 'light' });
  await page.waitForFunction(() => document.documentElement.dataset.theme === 'light');
  await delay(350);
  assert.notEqual(await cssColor(), darkHex);
  assert.equal(await paper(), rgb(darkHex));
  await click('排版与主题');
  const image = JSON.parse(values.bgimg);
  await waitPatch(() => label('日夜用纸').selectOption('day'), {
    bgimg: JSON.stringify({ ...image, selectedMode: 'day' }),
  });
  assert.equal(await paper(), rgb(await cssColor()));
  await page.getByText('选文标记', { exact: true }).click();
  assert.equal(await label('默认标注方式').inputValue(), 'highlight');
  assert.equal(await button('默认标注颜色 #81C784').getAttribute('aria-pressed'), 'true');
  await waitPatch(() => label('默认标注方式').selectOption('underline'), { annotationType: 'underline' });
  await waitPatch(() => button('默认标注颜色 #FFD700').click(), { annotationColor: 'FFD700' });
  await button('关闭排版').click();
  await select();
  await palette();
  await page.getByTitle('划线 · 当前颜色').waitFor();
  await tap(0.025, 0.5); // dismiss an active selection, never turn a page
  await page.getByTitle('划线 · 当前颜色').waitFor({ state: 'hidden' });
  await delay(1750);
  assert.equal(writes.length, 3);
  assert.equal(patches.length, 11);
  console.log(
    'PASS app paper follows the imported custom seed, fixed night survives system change, manual day keeps asset alignment, restored native mark, dismissal has no extra progress',
  );
}

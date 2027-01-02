// REFERENCE_PDF=1 node scripts/cloud_browser_epub_reference.mjs
// All HTTP and cloud state are intercepted by the shared synthetic harness.
import assert from 'node:assert/strict';
import { setTimeout as delay } from 'node:timers/promises';
import { revealReaderToolbar } from './cloud_browser_reader_tools.mjs';

export async function checkParallelPdf({ page, ready, click, shot, notes, writes, opened, books, origin, width, cfi, makeFreshPage }) {
  const ref = page.locator('[aria-label="参考阅读"]');
  const main = page.locator('.anx-pdf-book');
  const choose = async name => {
    const dialog = page.getByRole('dialog', { name: '并排阅读' });
    await dialog.getByRole('button', { name }).click();
    await dialog.waitFor({ state: 'hidden' });
  };
  const pageOf = (pane, n) => pane.locator('[data-pdf-page="' + n + '"]');
  const painted = async (pane, n) => {
    await pageOf(pane, n).locator('canvas').waitFor();
    if (pane === ref) await page.waitForFunction(() =>
      [...document.querySelectorAll('[data-pdf-reference] form[data-reader-toolbar] button')]
        .some(button => button.textContent === '从这里继续读' && !button.disabled));
    await delay(200);
  };
  const scroll = async pane => {
    const box = await pane.boundingBox();
    await page.mouse.move(box.x + box.width / 2, box.y + box.height * .6);
    await page.mouse.wheel(0, 100);
    await delay(400);
  };
  const select = async (pane, n) => {
    const span = pageOf(pane, n).locator('[data-pdf-offset]').first();
    await span.waitFor();
    await span.evaluate(el => {
      const selection = getSelection();
      const range = document.createRange();
      range.setStart(el.firstChild, 0);
      range.setEnd(el.firstChild, 4);
      selection.removeAllRanges();
      selection.addRange(range);
      el.dispatchEvent(new MouseEvent('mouseup', { bubbles: true }));
    });
    const menu = pane.locator('[data-pdf-selection]');
    await menu.waitFor();
    const [bounds, popup] = await Promise.all([pane.boundingBox(), menu.boundingBox()]);
    assert(popup.x >= bounds.x - 1 && popup.x + popup.width <= bounds.x + bounds.width + 1);
    assert(popup.y >= bounds.y - 1 && popup.y + popup.height <= bounds.y + bounds.height + 1);
    return menu;
  };
  const jump = async n => {
    const input = ref.getByLabel('参考页码');
    await input.fill(String(n));
    await input.press('Enter');
    await painted(ref, n);
  };
  const pdfMain = async n => {
    await page.goto(origin + '/read/pdf');
    await painted(main, n);
    assert.equal(await ref.count(), 0, 'main must open alone');
  };
  const compare = async () => {
    await revealReaderToolbar(page);
    await click('并排阅读');
  };

  await click('并排阅读');
  let release;
  const loading = new Promise(resolve => { release = resolve; });
  await page.route(/cited[.]pdf/, async route => { await loading; await route.fallback(); }, { times: 1 });
  try {
    await choose(/引文图册/);
    const number = ref.getByLabel('参考页码');
    await number.waitFor();
    assert(await number.isDisabled(), 'no page input before the PDF can accept it');
  } finally { release(); }
  await painted(ref, 1);
  const start = await cfi(0);
  await scroll(ref.locator('[data-pdf-viewport]'));
  await painted(ref, 2);
  assert.equal(await cfi(0), start);
  const popup = await select(ref, 2);
  await shot('mixed-selection');
  assert.equal(await popup.getByTitle('问 AI').count(), 0);
  await popup.getByTitle('整段').click();
  assert.equal(await page.evaluate(() => getSelection().toString()), '海上明月海上明月');
  await popup.getByTitle('撤销').click();
  assert.equal(await page.evaluate(() => getSelection().toString()), '海上明月');
  await popup.getByTitle('更多', { exact: true }).click();
  assert.equal(await popup.getByTitle('从选中处朗读').count(), 0);
  assert.equal(await popup.getByTitle('摘录卡').count(), 1);
  await popup.getByTitle('更多', { exact: true }).click();
  await scroll(page.locator('[data-epub-main]'));
  assert(await page.locator('[data-epub-main] iframe').evaluate(f => f === document.activeElement));
  assert.notEqual(await cfi(0), start);
  assert(await popup.isVisible());
  await popup.getByRole('button', { name: '标记', exact: true }).click();
  await page.waitForFunction(() => !document.querySelector('[data-pdf-selection]'));
  assert.equal(notes.at(-1)?.bookKey, 'pdf');
  assert.equal(notes.at(-1)?.content, '海上明月');
  await revealReaderToolbar(page, 1);
  const footer = ref.locator('.anx-pdf-reference-footer');
  assert(await footer.evaluate(el => el.scrollWidth <= el.clientWidth + 1));
  assert.deepEqual(await footer.locator('.anx-pdf-zoom button').evaluateAll(els => els.map(el => el.title)),
    ['参考页缩小', '参考页恢复原始比例', '参考页放大', '参考页适宽', '参考页适页']);
  await ref.getByTitle('参考页恢复原始比例').click();
  await ref.getByTitle('参考页放大').click();
  assert.equal(await ref.getByTitle('参考页恢复原始比例').textContent(), '110%');
  await ref.getByTitle('参考页缩小').click();
  await ref.getByTitle('参考页适页').click();
  await jump(6);
  assert.equal(await ref.locator('.anx-pdf-mark').count(), 0, 'page two notes must stay on page two');
  await delay(1700);
  assert(writes.length && writes.every(write => write.book === 'main'));
  assert(!opened.includes('pdf'));
  const position = books[0].lastReadPosition;
  await revealReaderToolbar(page, 1);
  await click('结束并排阅读');
  const fresh = await makeFreshPage();
  try {
    await fresh.goto(origin + '/read/main');
    await fresh.waitForFunction(() => document.querySelector('iframe')?.contentWindow.reader?.view?.lastLocation);
    assert.equal(await fresh.locator('[aria-label="参考阅读"]').count(), 0);
    await revealReaderToolbar(fresh);
    await fresh.getByTitle('并排阅读', { exact: true }).click();
    await fresh.locator('[data-pdf-reference] [data-pdf-page="6"] canvas').waitFor();
    assert.equal(books[0].lastReadPosition, position);
    assert.equal(await fresh.locator('iframe').evaluate(f => JSON.parse(new URL(f.src).searchParams.get('initialCfi'))), position);
  } finally { await fresh.close(); }
  console.log(width, 'PASS EPUB + PDF wheel, selection, annotation and clean browser restore');

  await pdfMain(1);
  await compare();
  await choose(/对照本书/);
  await painted(ref, 6);
  await ref.getByTitle('参考下一页').click();
  await painted(ref, 7);
  await ref.getByTitle('参考上一页').click();
  await painted(ref, 6);
  await scroll(ref.locator('[data-pdf-viewport]'));
  await painted(ref, 7);
  await page.keyboard.press('PageDown');
  await painted(ref, 8);
  assert(await pageOf(main, 1).isVisible());
  await main.locator('[data-pdf-viewport]').click();
  assert(await main.locator('[data-pdf-viewport]').evaluate(el => el === document.activeElement));
  assert(writes.every(write => write.book === 'main'));
  await shot('same-pdf');
  const promoted = page.waitForResponse(response => response.url().endsWith('/api/books/pdf/progress') &&
    response.ok() && response.request().postDataJSON()?.lastReadPosition === 'epubcfi(/6/16)');
  await ref.getByText('从这里继续读').click();
  await painted(main, 8);
  await promoted;
  assert.equal(books[2].lastReadPosition, 'epubcfi(/6/16)');
  assert.equal(await ref.count(), 0);
  await compare();
  await painted(ref, 8);
  await click('更换参考书');
  await page.route('**/api/pdf/secondPdf/corrections?*', route => route.fulfill({ json: {
    id: 'secondPdf', items: [{ id: 'secondPdf/4', revision: '1', data: {
      lines: [{ text: '海风吹过山林', box: [.15, .12, .75, .21] }],
    } }],
  } }));
  await choose(/第二图册/);
  await painted(ref, 4);
  const line = ref.getByLabel('识别行 · 海风吹过山林');
  await line.waitFor();
  const lineBox = await line.boundingBox();
  const y = lineBox.y + lineBox.height / 2;
  await page.mouse.move(lineBox.x + 2, y);
  await page.mouse.down();
  await page.mouse.move(lineBox.x + lineBox.width * .42, y, { steps: 10 });
  await page.mouse.up();
  const scan = ref.locator('[data-pdf-selection]');
  await scan.getByText('识别区域 · 拖动选区边缘调整范围').waitFor();
  assert.equal(await scan.getByTitle('问 AI').count(), 0);
  assert.equal(await scan.getByTitle('整句').count(), 0);
  await shot('reference-ocr');
  await scan.getByTitle('更多', { exact: true }).click();
  assert.equal(await scan.getByTitle('从选中处朗读').count(), 0);
  await scan.getByTitle('标记样式').click();
  await scan.getByTitle('切换参考标注方式').waitFor();
  await scan.getByTitle('关闭选文菜单').click();
  assert(await pageOf(main, 8).isVisible());
  console.log(width, 'PASS reference OCR selection, dedicated mark palette and independent page');
  await jump(5);
  await select(ref, 5);
  const before = writes.length;
  const currentMenu = await select(main, 8);
  assert(await currentMenu.evaluate(el => el.scrollHeight <= el.clientHeight + 1), 'the scope buttons fit in the primary pane');
  assert.equal(await ref.locator('[data-pdf-selection]').count(), 0);
  await scroll(ref.locator('[data-pdf-viewport]'));
  await painted(ref, 6);
  assert(await main.locator('[data-pdf-selection]').isVisible());
  await shot('two-pdfs');
  await page.keyboard.press('Escape');
  await main.locator('[data-pdf-selection]').waitFor({ state: 'hidden' });
  await delay(750);
  assert.equal(writes.length, before);
  assert.equal(books[3].lastReadPosition, 'epubcfi(/6/8)');
  assert(!opened.includes('secondPdf'));
  await revealReaderToolbar(page, 1);
  await click('结束并排阅读');
  await pdfMain(8);
  await compare();
  await painted(ref, 6);
  assert(await pageOf(main, 8).isVisible());
  books[3].fileSha256 = 'new-version';
  await ref.getByText('从这里继续读').click();
  await ref.getByText(/参考书已删除/).waitFor();
  assert.equal(writes.length, before);
  await revealReaderToolbar(page, 1);
  await click('结束并排阅读');
  await compare();
  await page.getByRole('dialog').getByText(/参考书已删除/).waitFor();
  await choose(/文字笔记/);
  await ready(0);
  await shot('pdf-markdown');
  const originalText = await cfi(0);
  await scroll(ref);
  const wheeledText = await cfi(0);
  assert.notEqual(wheeledText, originalText);
  await page.keyboard.press('PageDown');
  await page.waitForFunction(last =>
    document.querySelector('iframe').contentWindow.reader.view.lastLocation.cfi !== last, wheeledText);
  const movedText = await cfi(0);
  assert(await pageOf(main, 8).isVisible());
  assert.equal(writes.length, before);
  await revealReaderToolbar(page, 1);
  await click('结束并排阅读');
  await page.route('**/api/books/pdf/preferences?*', r => r.fulfill({
    json: { verified: true, revision: '2', values: { viewMode: 'verticalScroll' } },
  }));
  await pdfMain(8);
  await main.locator('[data-pdf-slot="9"]').waitFor({ state: 'attached' });
  await delay(800);
  await compare();
  await ready(0);
  await delay(1000);
  assert.equal(await ref.locator('iframe').evaluate(f => JSON.parse(new URL(f.src).searchParams.get('initialCfi'))), movedText);
  const readingLine = () => main.locator('[data-pdf-viewport]').evaluate(el => {
    const top = el.getBoundingClientRect().top + el.clientHeight * .3;
    return [...el.querySelectorAll('[data-pdf-slot]')].find(slot => {
      const box = slot.getBoundingClientRect();
      return box.top <= top && box.bottom >= top;
    })?.dataset.pdfSlot;
  });
  assert.equal(await readingLine(), '8', 'scroll position after pairing');
  await revealReaderToolbar(page, 1);
  await click('结束并排阅读');
  await delay(950);
  assert.equal(await readingLine(), '8', 'scroll position after close');
  assert.equal(writes.length, before, 'restoring and resizing in continuous mode do not move progress');
  const box = await main.locator('[data-pdf-viewport]').boundingBox();
  const paper = await pageOf(main, 8).boundingBox();
  await page.mouse.move(box.x + box.width / 2, box.y + box.height * .6);
  await page.mouse.wheel(0, -Math.round(paper.height + 20));
  // Wait for the browser to dispatch its wheel events and for the
  // newly visible PDF.js page to paint before the saved location arrives.
  const started = Date.now();
  while (writes.length === before && Date.now() - started < 8000) await delay(50);
  console.log(width, 'scroll confirmation ms', Date.now() - started);
  await delay(800);
  assert.equal(await readingLine(), '7', 'deliberate scrolling still reaches another page');
  assert.equal(books[2].lastReadPosition, 'epubcfi(/6/14)');
  assert.equal(writes.length, before + 1);
  console.log(width, 'PASS continuous PDF resize held page 8 on open/close, deliberate scroll saved page 7');
  console.log(width, 'PASS same PDF and double PDF, page jump, keyboard, promotion, stale edition, PDF + Markdown');
}

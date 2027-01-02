// Invoke through READER_ACTIONS=1 node scripts/cloud_browser_epub_reference.mjs.
// The shared harness intercepts all HTTP and supplies fresh books at each width.
import assert from 'node:assert/strict';
import { setTimeout as delay } from 'node:timers/promises';

export async function testReaderActions({ page, click, ready, shot, notes, writes, books, origin }) {
  const button = (name) => page.getByRole('button', { name, exact: true });
  const slider = page.getByRole('slider', { name: '阅读进度' });
  const bounds = await slider.boundingBox();
  assert(bounds?.width > 30);
  const x = (n) => bounds.x + bounds.width * n,
    y = bounds.y + bounds.height / 2;
  await page.locator('iframe').evaluate((f) => {
    const w = f.contentWindow,
      original = w.goToPercent;
    w.calls = [];
    w.goToPercent = (...args) => {
      w.calls.push(args);
      return original(...args);
    };
  });
  const calls = () => page.locator('iframe').evaluate((f) => f.contentWindow.calls);
  await page.mouse.move(x(0.1), y);
  await page.mouse.down();
  await page.mouse.move(x(0.7), y, { steps: 8 });
  assert.equal((await calls()).length, 0);
  assert(+(await slider.inputValue()) > 600);
  await shot('drag');
  await page.mouse.up();
  await page.waitForFunction(() => document.querySelector('iframe').contentWindow.calls.length);
  const [[fraction, id]] = await calls();
  assert(fraction > 0.6 && id > 0);
  await delay(1750);
  assert.equal((await calls()).length, 1);
  assert.equal(writes.length, 1);
  assert(writes[0].lastReadPosition.startsWith('epubcfi(/6/4'));
  await slider.press('ArrowLeft');
  await delay(450);
  assert.equal((await calls())[1][1], id + 1);
  // The actual frame can deliver an older relocate after the next seek.
  const current = await slider.inputValue();
  await page
    .frames()
    .find((f) => f.url().includes('reader-frame.html'))
    .evaluate((id) => {
      const frameToken = new URL(location.href).searchParams.get('frameToken');
      for (const name of ['onRelocated', 'onReadingPosition']) {
        parent.postMessage(
          {
            __anxFoliate: true,
            frameToken,
            type: 'event',
            name,
            data: { seekId: id, percentage: 0.02, cfi: 'epubcfi(/6/2)' },
          },
          location.origin,
        );
      }
    }, id);
  await delay(1650);
  assert.equal(await slider.inputValue(), current);
  assert.notEqual(writes.at(-1)?.lastReadPosition, 'epubcfi(/6/2)');
  console.log(
    'PASS drag previews only, release seeks once, keyboard increments seek ID, late display and save callbacks ignored',
  );
  await page.goto(origin + '/read/main?cfi=' + encodeURIComponent('epubcfi(/6/2)') + '&sha=main-edition');
  await ready(0);
  async function selectEpub() {
    await page
      .locator('iframe')
      .first()
      .evaluate((f) => {
        const w = f.contentWindow,
          d = w.reader.view.renderer.getContents()[0].doc;
        const t = d.querySelector('p').firstChild;
        const range = d.createRange();
        range.setStart(t, 2);
        range.setEnd(t, 6);
        const sel = d.getSelection();
        sel.removeAllRanges();
        sel.addRange(range);
        d.dispatchEvent(new w.PointerEvent('pointerup', { bubbles: true }));
      });
  }
  await selectEpub();
  await button('更多').click();
  await button('标记样式').click();
  await click('高亮 · 晴空蓝');
  await delay(500);
  assert(notes.some((n) => n.bookKey === 'main' && n.type === 'highlight'));
  await page.goto(origin + '/read/pdf');
  await page.locator('[data-pdf-page="1"] canvas').waitFor();
  const jump = page.getByLabel('跳转页码');
  await jump.fill('2');
  await jump.press('Enter');
  await jump.blur();
  const selectPdf = (start = 4) =>
    page
      .locator('[data-pdf-offset]')
      .filter({ hasText: '海上明月海上明月' })
      .evaluate((el, start) => {
        if (!el.isConnected) throw new Error('PDF.js replaced the text layer before selection');
        const range = document.createRange();
        range.setStart(el.firstChild, start);
        range.setEnd(el.firstChild, start + 4);
        getSelection().removeAllRanges();
        getSelection().addRange(range);
        if (getSelection().toString() !== '海上明月') throw new Error('No active PDF text range');
        el.dispatchEvent(new MouseEvent('mouseup', { bubbles: true }));
      }, start);
  const menu = page.getByRole('group', { name: 'PDF 选文操作', exact: true });
  const requests = [];
  await page.route(/\/api\/translate(?:\?|\/|$)/, (route) => {
    const req = route.request();
    if (new URL(req.url()).pathname === '/api/translate/profile')
      return route.fulfill({ json: { scope: 'test', provider: 'fake', targetLang: 'zh-CN' } });
    const body = req.postDataJSON();
    requests.push(body);
    return route.fulfill({
      json: body.texts
        ? { translation: 'A bright moon over the sea.' }
        : { explanation: '**月亮**升起来了。\n\n这段文字位于第二页。' },
    });
  });
  await page.evaluate(() => {
    window.opened = [];
    window.open = (...args) => window.opened.push(args);
    Object.defineProperty(navigator, 'clipboard', {
      configurable: true,
      value: {
        writeText: async (s) => {
          if (!window.canCopy) throw new Error('denied');
          window.copied = s;
        },
      },
    });
  });
  await selectPdf();
  await menu.waitFor();
  assert(
    await menu.evaluate((el) => {
      const r = el.getBoundingClientRect();
      return (
        r.x >= 0 &&
        r.y >= 0 &&
        r.right <= innerWidth &&
        r.bottom <= innerHeight &&
        el.scrollWidth <= el.clientWidth + 1 &&
        [...el.querySelectorAll('button')].every((b) => b.clientWidth >= 48 && b.clientHeight >= 48)
      );
    }),
  );
  assert.equal(await button('暂存为出处').count(), 0);
  assert.equal(await button('从选中处朗读').count(), 0);
  await click('更多');
  assert.equal(await button('从选中处朗读').count(), 1);
  await click('更多');
  await shot('pdf-selection');
  await click('复制');
  await menu
    .getByRole('alert')
    .getByText(/无法复制/)
    .waitFor();
  await page.evaluate(() => (window.canCopy = true));
  await click('复制');
  await menu.waitFor({ state: 'hidden' });
  assert.equal(await page.evaluate(() => window.copied), '海上明月');
  await selectPdf();
  await click('更多');
  await click('网页搜索');
  assert.equal(await menu.locator('a').count(), 0);
  assert.equal(await page.evaluate(() => window.opened.length), 0);
  await click('在新标签页搜索');
  const [[href, target, rel]] = await page.evaluate(() => window.opened);
  assert.equal(new URL(href).searchParams.get('q'), '海上明月');
  assert.equal(target, '_blank');
  assert.deepEqual(rel.split(','), ['noopener', 'noreferrer']);
  await page.getByLabel('网页搜索引擎').selectOption('必应');
  assert.equal(await page.evaluate(() => window.opened.length), 1);
  await click('在新标签页搜索');
  const opened = await page.evaluate(() => window.opened);
  assert.equal(opened.length, 2);
  assert.equal(new URL(opened[1][0]).host, 'www.bing.com');
  assert.equal(new URL(opened[1][0]).searchParams.get('q'), '海上明月');
  await shot('pdf-search');
  assert.equal(requests.length, 0);
  await click('翻译');
  await menu.getByText('A bright moon over the sea.').waitFor();
  await click('解释');
  await menu.getByText('月亮', { exact: true }).waitFor();
  assert.equal(await button('解释').getAttribute('aria-pressed'), 'true');
  assert.equal(await button('翻译').getAttribute('aria-pressed'), 'false');
  assert.deepEqual(requests[0].texts, ['海上明月']);
  assert.equal(requests[1].text, '海上明月');
  assert.equal(requests[1].context.before, '海上明月');
  assert(requests[1].context.after.trimStart().startsWith('中文检索第三节'));
  assert.equal(requests.length, 2);
  await shot('pdf-explain');
  await click('关闭结果');
  await click('更多');
  await click('标记样式');
  await page.keyboard.press('Escape');
  await button('暂存为出处').waitFor();
  await page.goBack();
  await button('暂存为出处').waitFor({ state: 'hidden' });
  await button('写想法').waitFor();
  await click('关闭选文菜单');
  await menu.waitFor({ state: 'hidden' });
  await selectPdf();
  await page.locator('[data-pdf-page="2"] canvas').evaluate((el) => {
    el.dispatchEvent(
      new PointerEvent('pointerdown', { isPrimary: true, bubbles: true, clientX: 5, clientY: 5 }),
    );
    el.dispatchEvent(new MouseEvent('click', { bubbles: true, clientX: 5, clientY: 5 }));
  });
  await menu.waitFor({ state: 'hidden' });
  assert.equal(await jump.inputValue(), '2');
  await selectPdf();
  await click('更多');
  await click('标记样式');
  console.log(
    'PASS PDF clipboard failure and retry, explicit engine search, translation and explanation, nested Escape, Back, X and outside dismissal',
  );
  await click('切换标注方式');
  await shot('underline-menu');
  await click('划线 · 晴空蓝');
  await page.locator('.anx-pdf-mark[style*="border-bottom"]').first().waitFor();
  await delay(350);
  const underline = notes.find((n) => n.type === 'underline');
  assert.equal(underline.cfi, 'pdf-sel:v1:p=2&s=4&e=8');
  await selectPdf();
  await click('更多');
  await click('标记样式');
  await click('划线 · 嫩芽绿');
  await delay(500);
  assert.equal(notes.filter((n) => n.type === 'underline').length, 1);
  assert.equal(underline.color, '81C784');
  await shot('underline');
  console.log(
    'PASS PDF selection search target (no external request), underline second occurrence and recolor',
  );
  await selectPdf(0);
  await click('写想法');
  await button('添加出处').click();
  await page
    .getByRole('dialog')
    .getByRole('button', { name: /海上见闻/ })
    .click();
  await page.getByTestId('thought-input').fill('核对原书');
  await button('发送想法').click();
  await page.locator('[data-thread-note]').getByText('核对原书', { exact: true }).waitFor();
  await delay(1000);
  const originalCount = writes.length;
  const source = page.getByText(/出处 · 海上见闻/);
  await source.click();
  await button('在参考窗打开原书').click();
  await ready(0);
  await page.getByText('从这里继续读').waitFor();
  assert.equal(await page.getByText(/未能核对这段原文/).count(), 0);
  await shot('from-pdf');
  await click('结束并排阅读');
  await page.locator('[data-thread-note]').getByText('核对原书', { exact: true }).waitFor();
  assert.equal(await jump.inputValue(), '2');
  assert.equal(await button('回复').count(), 0);
  await page.getByTestId('thought-input').fill('保留这条回复');
  await button('发送想法').click();
  await page.locator('[data-thread-note]').getByText('保留这条回复', { exact: true }).waitFor();
  await delay(350);
  await page.getByLabel('第 1 条消息的更多操作').click();
  await page.getByTitle('编辑', { exact: true }).first().click();
  await button('更换出处').click();
  await page
    .getByRole('dialog')
    .getByRole('button', { name: /引文图册/ })
    .click();
  await button('保存').click();
  await page.locator('[data-thread-note]').getByText('保留这条回复', { exact: true }).waitFor();
  await delay(400);
  const thought = notes.find((n) => n.readerNote === '核对原书');
  assert.equal(JSON.parse(thought.referenceJson).cfi, underline.cfi);
  assert.equal(thought.branch, undefined);
  const pdfSource = page.getByText(/出处 · 引文图册/);
  await pdfSource.click();
  await button('在参考窗打开原书').click();
  const dialog = page.getByRole('dialog');
  await dialog.locator('[data-pdf-page="2"] .anx-pdf-mark').first().waitFor();
  await shot('from-pdf-pdf');
  await dialog.getByText('下一页').click();
  await dialog.locator('[data-pdf-page="3"]').waitFor();
  await page.keyboard.press('Escape');
  await dialog.waitFor({ state: 'hidden' });
  assert.equal(await jump.inputValue(), '2');
  assert.equal(writes.length, originalCount);
  await page.getByLabel('第 1 条消息的更多操作').click();
  await page.getByTitle('编辑', { exact: true }).first().click();
  await button('移除出处').click();
  await button('保存').click();
  await delay(450);
  assert.equal(thought.referenceJson, null);
  await page.locator('[data-thread-note]').getByText('保留这条回复', { exact: true }).waitFor();
  console.log('PASS PDF thought opens EPUB and PDF, replacement/removal preserves replies, no progress');
  notes.push({
    ...underline,
    noteKey: 'rectangle',
    content: '框选区域测试',
    cfi: 'pdf-rect:v1:p=2&r=0.1,0.2,0.5,0.7',
    type: 'highlight',
  });
  await page.goto(origin + '/read/main');
  await ready(0);
  await selectEpub();
  await button('写想法').click();
  await button('添加出处').click();
  await page
    .getByRole('dialog')
    .getByRole('button', { name: /引文图册/ })
    .filter({ hasText: '海上明月' })
    .first()
    .click();
  await page.getByTestId('thought-input').fill('参阅图册');
  await button('发送想法').click();
  await page.locator('[data-thread-note]').getByText('参阅图册', { exact: true }).waitFor();
  await delay(1750);
  const count = writes.length;
  await pdfSource.click();
  books[2].fileSha256 = 'revised';
  await button('在参考窗打开原书').click();
  await page.getByText(/原件缺失、版本不符/).waitFor();
  books[2].fileSha256 = 'test-pdf';
  await button('在参考窗打开原书').click();
  await dialog.locator('[data-pdf-page="2"] .anx-pdf-mark').first().waitFor();
  await shot('from-epub');
  await page.goBack();
  await dialog.waitFor({ state: 'hidden' });
  await page.locator('[data-thread-note]').getByText('参阅图册', { exact: true }).waitFor();
  assert.equal(writes.length, count);
  await page.getByLabel('第 1 条消息的更多操作').click();
  await page.getByTitle('编辑', { exact: true }).first().click();
  await button('更换出处').click();
  await dialog.getByRole('button', { name: /框选区域测试/ }).click();
  await button('保存').click();
  await delay(350);
  await pdfSource.click();
  await button('在参考窗打开原书').click();
  await dialog.locator('[data-pdf-preview-region]').waitFor();
  await dialog.getByText('放大').click();
  await shot('region');
  await button('关闭出处预览').click();
  assert.equal(writes.length, count);
  console.log(
    'PASS EPUB to PDF text and rectangle, mismatched digest blocked, Back keeps thread and progress',
  );
  const { disableActionLabels } = await import('./cloud_browser_selection_menu.mjs');
  if (page.viewportSize().width < 500) await page.setViewportSize({ width: 320, height: 640 });
  await page.emulateMedia({ colorScheme: 'dark' });
  await disableActionLabels(page, origin + '/read/pdf');
  await page.locator('[data-pdf-page="2"] canvas').waitFor();
  await selectPdf();
  await menu.waitFor();
  assert(
    await menu.evaluate((el) => {
      const buttons = [...el.querySelectorAll('button')];
      return (
        buttons.length === 13 &&
        el.scrollWidth <= el.clientWidth + 1 &&
        buttons.every(
          (b) =>
            b.title &&
            b.getAttribute('aria-label') === b.title &&
            !b.innerText &&
            b.clientWidth >= 48 &&
            b.clientHeight >= 48,
        )
      );
    }),
  );
  await click('更多');
  await click('网页搜索');
  assert.equal(await page.getByLabel('网页搜索引擎').inputValue(), '必应');
  await click('解释');
  await menu.getByText('月亮', { exact: true }).waitFor();
  await shot('pdf-icons');
  await click('更多');
  await click('摘录卡');
  await button('复制摘录文本').waitFor();
  await button('下载 PNG').waitFor();
  await page.keyboard.press('Escape');
  await button('下载 PNG').waitFor({ state: 'hidden' });
  assert.equal(writes.length, count);
  console.log(
    'PASS PDF labels disabled in Settings, 48px controls, remembered search engine, dark result, unrestricted excerpt card, no extra progress',
  );
}

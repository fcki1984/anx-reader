// SELECTION_MENU=1 node scripts/cloud_browser_epub_reference.mjs
import assert from 'node:assert/strict';
import { setTimeout as delay } from 'node:timers/promises';

export async function checkSelection({ page, ready, choose, click, shot, notes, writes, patches, width }) {
  const sources = [];
  const rules = [];
  await page.route(/\/api\/reading-data\/replacements/, (route) => {
    const req = route.request();
    if (req.method() === 'GET') return route.fulfill({ json: { items: rules } });
    assert.equal(req.method(), 'PUT');
    const id = new URL(req.url()).pathname.split('/').pop();
    rules.push({ id, revision: '1', data: req.postDataJSON().data });
    return route.fulfill({ json: { ok: true, id } });
  });
  await page.route(/\/api\/translate(?:\?|\/|$)/, async (route) => {
    const req = route.request();
    if (new URL(req.url()).pathname === '/api/translate/profile') {
      return route.fulfill({ json: { scope: 'test', provider: 'fake', targetLang: 'zh-CN' } });
    }
    const body = req.postDataJSON();
    sources.push(body);
    if (body.texts) return route.fulfill({ json: { translation: '临时译文，海上风平浪静。' } });
    return route.fulfill({ json: { explanation: '原文指当时海上十分平静。\n第二行说明。' } });
  });
  const button = (name) => page.getByRole('button', { name, exact: true });
  const select = async (index = 0, footnote = false) => {
    const text = await page
      .locator('iframe')
      .nth(index)
      .evaluate((f, footnote) => {
        const w = f.contentWindow,
          view = w.reader.view;
        const { doc, index } = view.renderer.getContents()[0];
        const range = doc.createRange();
        range.setStart(doc.querySelector('p').firstChild, 2);
        range.setEnd(doc.querySelector('p').firstChild, 6);
        const text = footnote ? '脚注 & # 100%?' : range.toString();
        w.flutter_inappwebview.callHandler('onSelectionEnd', {
          text,
          cfi: footnote ? '' : view.getCFI(index, range),
          top: 0.18,
          bottom: 0.24,
          footnote,
          contextText: '合成上下文',
        });
        return text;
      }, footnote);
    await button('复制').waitFor();
    return text;
  };
  const spy = () =>
    page.evaluate(() => {
      window.opened = [];
      window.open = (...args) => window.opened.push(args);
      Object.defineProperty(navigator, 'clipboard', {
        configurable: true,
        value: {
          writeText: async (s) => {
            window.copied = s;
          },
        },
      });
    });
  const opened = () => page.evaluate(() => window.opened);
  const menu = page.getByRole('group', { name: '选文操作', exact: true });
  const verify = async (labels) => {
    const layout = await menu.evaluate((el) => ({
      fit: el.scrollWidth <= el.clientWidth + 1,
      actions: [...el.querySelectorAll('button')].map((b) => ({
        title: b.title,
        label: b.getAttribute('aria-label'),
        caption: b.innerText,
        size: Math.min(b.getBoundingClientRect().width, b.getBoundingClientRect().height),
      })),
    }));
    assert(layout.fit);
    assert.deepEqual(
      layout.actions.map((a) => a.title),
      ['复制', '写想法', '翻译', '解释', '问 AI', '标记', '更多', '选词', '整句', '整段', '加上段', '撤销'],
    );
    for (const a of layout.actions) {
      assert(a.size >= 48, JSON.stringify(a));
      assert.equal(a.title, a.label);
      assert.equal(a.caption, labels ? a.title : '');
    }
    assert.equal(await button('朗读').count(), 0);
    assert.equal(await button('网页搜索').count(), 0);
  };
  if (process.env.ENGINE === 'webkit' && width === 1280) {
    // Reproduce a sandbox keeping its native selection while chapter event
    // callbacks are silent. Leave browser defaults and the host bridge intact.
    const frame = page.locator('iframe').first();
    const points = await frame.evaluate(async (outer) => {
      const { doc } = outer.contentWindow.reader.view.renderer.getContents()[0];
      await doc.fonts.ready;
      const events = new AbortController();
      outer.restoreInput = () => events.abort();
      for (const type of ['pointerdown', 'mousedown', 'pointerup', 'mouseup', 'click', 'selectionchange'])
        doc.defaultView.addEventListener(type, (e) => e.stopImmediatePropagation(), {
          capture: true,
          signal: events.signal,
        });
      const range = doc.createRange();
      range.setStart(doc.querySelector('p').firstChild, 2);
      range.setEnd(doc.querySelector('p').firstChild, 6);
      doc.getSelection().addRange(range);
      const a = outer.getBoundingClientRect(),
        b = doc.defaultView.frameElement.getBoundingClientRect();
      const r = range.getBoundingClientRect();
      return { x: a.left + b.left + r.left, y: a.top + b.top + r.top + r.height / 2, width: r.width };
    });
    try {
      await delay(350);
      assert.equal(await menu.count(), 0, 'programmatic selection must stay quiet');
      await frame.evaluate((f) =>
        f.contentWindow.reader.view.renderer.getContents()[0].doc.getSelection().removeAllRanges(),
      );
      await page.mouse.move(points.x + 1, points.y);
      await page.mouse.down();
      await page.mouse.move(points.x + points.width - 1, points.y, { steps: 6 });
      await delay(600);
      assert.equal(await menu.count(), 0, 'do not finish a drag while the mouse is held');
      await page.mouse.up();
      await button('写想法').waitFor();
      assert.equal(
        await frame.evaluate((f) =>
          f.contentWindow.reader.view.renderer.getContents()[0].doc.getSelection().toString(),
        ),
        'Line',
      );
      await page.mouse.click(points.x + points.width + 12, points.y, { delay: 120 });
      await menu.waitFor({ state: 'hidden' });
      console.log('PASS silent chapter, programmatic range, held drag, real release and dismissal');
    } finally {
      await frame.evaluate((f) => f.restoreInput());
    }
  }
  await spy();
  assert.equal(await select(), 'Line');
  await verify(true);
  await shot('main');
  await click('更多');
  assert.equal(await button('整句').count(), 0);
  assert.equal(await button('更多').getAttribute('aria-pressed'), 'true');
  await shot('extra');
  await click('标记样式');
  await shot('color');
  await click('返回更多');
  await click('网页搜索');
  const engines = page.getByLabel('网页搜索引擎');
  await engines.selectOption('必应');
  assert.deepEqual(await opened(), []);
  assert.deepEqual(sources, []);
  assert.deepEqual(patches, []);
  assert.deepEqual(notes, []);
  await shot('search');
  await page.keyboard.press('Escape');
  await button('网页搜索').waitFor();
  await click('更多');
  await click('整句');
  await page.waitForFunction(
    () => document.querySelector('[title="整句"]')?.getAttribute('aria-pressed') === 'true',
  );
  await click('撤销');
  await page.waitForFunction(() => document.querySelector('[title="撤销"]')?.disabled);
  await click('翻译');
  const answer = page.getByTestId('epub-inline-translation');
  await answer.getByText('临时译文，海上风平浪静。').waitFor();
  assert.deepEqual(sources[0].texts, ['Line']);
  assert.equal(await button('翻译').getAttribute('aria-pressed'), 'true');
  assert.equal(await button('整句').count(), 0);
  await shot('translated');
  await click('解释');
  await answer.getByText(/第二行说明/).waitFor();
  assert.equal(sources[1].context, '合成上下文');
  assert.equal(await button('解释').getAttribute('aria-pressed'), 'true');
  assert.equal(await button('翻译').getAttribute('aria-pressed'), 'false');
  assert.equal(await answer.getByText(/临时译文/).count(), 0);
  assert(
    await answer.locator('[role=status]').evaluate((el) => parseFloat(getComputedStyle(el).fontSize) >= 16),
  );
  await shot('explain');
  await click('关闭结果');
  await click('标记');
  await menu.waitFor({ state: 'hidden' });
  assert.equal(notes.length, 1);
  assert.equal(notes[0].content, 'Line');
  assert.equal(notes[0].color, '66CCFF');
  assert.deepEqual(patches, []);
  console.log(
    'PASS seven actions, separate scopes and extras, undo, mode switches, both synthetic responses, direct mark without preference writes',
  );
  const text = await select(0, true);
  for (const label of ['写想法', '标记', '整句']) assert.equal(await button(label).count(), 0);
  await click('更多');
  for (const label of ['暂存为出处', '替换净化', '标记样式']) assert.equal(await button(label).count(), 0);
  await click('网页搜索');
  assert.equal(await engines.inputValue(), '必应');
  assert.deepEqual(await opened(), []);
  await click('在新标签页搜索');
  assert.deepEqual(await opened(), [
    ['https://www.bing.com/search?q=' + encodeURIComponent(text), '_blank', 'noopener,noreferrer'],
  ]);
  await click('复制');
  await menu.waitFor({ state: 'hidden' });
  assert.equal(await page.evaluate(() => window.copied), text);
  console.log(
    'PASS footnote capabilities, explicit encoded search via window.open stub, no earlier navigation, clipboard stub',
  );
  await choose(true);
  assert.equal(await select(1), 'Wave');
  assert.equal(await button('问 AI').count(), 0);
  await click('解释');
  await answer.getByText(/第二行说明/).waitFor();
  assert.equal(sources[2].bookKey, 'other');
  await shot('reference');
  await click('写想法');
  await page.locator('form textarea').fill('参考书独立想法');
  await button('发送想法').click();
  await page.locator('[data-thread-note]').getByText('参考书独立想法').waitFor();
  assert(
    notes.some((n) => n.bookKey === 'other' && n.content === 'Wave' && n.readerNote === '参考书独立想法'),
  );
  await button('关闭想法面板').click();
  await select(1);
  await click('更多');
  await click('替换净化');
  await button('替换选文').click();
  assert.equal(await page.getByPlaceholder('查找内容').inputValue(), 'Wave');
  const scope = await page.getByLabel('替换范围').inputValue();
  const expected = await page.evaluate(async () => {
    const { digest } = await import('/src/reader/useEpubStyle.ts');
    return digest(JSON.stringify('other'));
  });
  assert.equal(scope, expected);
  await page.getByPlaceholder('替换为，留空即移除').fill('浪花');
  await button('保存规则').click();
  await button('关闭参考书替换规则').waitFor({ state: 'hidden' });
  await ready(1);
  await page.waitForFunction(() =>
    document
      .querySelectorAll('iframe')[1]
      ?.contentWindow.reader?.view?.renderer?.getContents()[0]
      ?.doc.body.innerText.includes('浪花'),
  );
  assert.equal(rules.length, 1);
  assert.equal(rules[0].data.book, expected);
  assert(
    await page
      .locator('iframe')
      .first()
      .evaluate((f) =>
        f.contentWindow.reader.view.renderer.getContents()[0].doc.body.innerText.includes('Line'),
      ),
  );
  await shot('reference-rule');
  console.log('PASS reference replacement applies to its own book with no progress writes');
  await click('结束并排阅读');
  assert.deepEqual(writes, []);
  if (width < 500) await page.setViewportSize({ width: 320, height: 640 });
  await page.emulateMedia({ colorScheme: 'dark' });
  await page.waitForFunction(() => document.documentElement.dataset.theme === 'dark');
  await disableActionLabels(page, page.url());
  await ready(0);
  await spy();
  await select();
  await verify(false);
  await shot('icons');
  await click('更多');
  await click('网页搜索');
  assert.equal(await engines.inputValue(), '必应');
  assert.equal(await button('在新标签页搜索').innerText(), '');
  await click('解释');
  await answer.getByText(/第二行说明/).waitFor();
  await shot('dark');
  await delay(1650);
  assert.equal(sources.length, 4);
  assert.deepEqual(await opened(), []);
  assert.deepEqual(writes, []);
  assert.deepEqual(patches, []);
  console.log(
    'PASS independent reference explanation and thought, remembered engine, icon targets at least 48px, no progress or preference writes',
  );
}

export async function disableActionLabels(page, readerUrl) {
  await page.route(/\/api\/services\/config$/, (route) =>
    route.fulfill({
      json: {
        ai: { activeProviderId: '', providers: [] },
        translate: {
          provider: 'custom', baseUrl: '', sourceLang: 'auto', targetLang: 'zh-CN',
          defaultMode: 'off', stackedMobile: false,
        },
        tts: { engine: 'browser', baseUrl: '', model: '', voice: '', speed: 1 },
        revision: 1,
      },
    }),
  );
  const values = {};
  const settingsWrites = [];
  await page.route(/\/api\/preferences\/(values\/)?appearance$/, (route) => {
    const req = route.request();
    if (req.method() === 'PATCH') {
      settingsWrites.push(req.postDataJSON());
      Object.assign(values, settingsWrites.at(-1));
    }
    return route.fulfill({ json: { values, conflicts: [] } });
  });
  await page.goto(new URL('/settings?section=appearance', readerUrl).href);
  const labels = page.getByLabel('选文操作标签', { exact: true });
  assert(await labels.isChecked());
  const saved = page.waitForResponse(r => r.url().endsWith('/api/preferences/appearance') &&
    r.request().method() === 'PATCH' && r.ok());
  await labels.uncheck();
  await saved;
  assert.deepEqual(settingsWrites, [{ showActionLabels: false }]);
  await page.goto(readerUrl);
}

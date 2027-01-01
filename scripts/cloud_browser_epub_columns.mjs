import assert from 'node:assert/strict';
import { setTimeout as delay } from 'node:timers/promises';

export async function checkColumns({ page, ready, click, shot, cfi, width, values, patches }) {
  const state = (i) => page.locator('iframe').nth(i).evaluate((frame) => {
    const renderer = frame.contentWindow.reader.view.renderer;
    return {
      count: renderer.heads?.length,
      maxColumnCount: renderer.getAttribute('max-column-count'),
      spread: renderer.shadowRoot?.getElementById('top')?.classList.contains('spread'),
      width: frame.clientWidth,
    };
  });
  const waitState = async (count, columns, label) => {
    await page.waitForFunction(([count, columns]) => {
      const frames = [...document.querySelectorAll('iframe')];
      return frames.length === count && frames.every((frame) => {
        const renderer = frame.contentWindow.reader?.view?.renderer;
        return renderer?.heads?.length === columns && renderer.shadowRoot?.getElementById('top');
      });
    }, [count, columns], { timeout: 12000 }).catch(async (error) => {
      console.error(label, await page.locator('iframe').evaluateAll((frames) => frames.map((frame) => {
        const renderer = frame.contentWindow.reader?.view?.renderer;
        return renderer && { columns: renderer.heads?.length, max: renderer.getAttribute('max-column-count') };
      })));
      throw error;
    });
    const states = await Promise.all(Array.from({ length: count }, (_, i) => state(i)));
    assert.deepEqual(states.map((x) => x.count), Array(count).fill(columns), `${label}: actual page columns`);
    return states;
  };
  const open = async (other) => {
    await click('并排阅读');
    const picker = page.getByRole('dialog', { name: '并排阅读' });
    const pane = page.getByRole('region', { name: '参考阅读' });
    await picker.or(pane).first().waitFor();
    if (await pane.isVisible()) {
      await ready(1);
      await click('更换参考书');
    }
    if (other) await page.getByPlaceholder('按书名或作者查找电子书、PDF 或漫画').fill('另一位');
    await picker.getByRole('button', { name: other ? /对照译本/ : /对照本书/ }).click();
    await page.waitForFunction(() => document.querySelectorAll('iframe').length === 2);
    await ready(1);
  };
  const turn = async (i) => {
    const before = await cfi(i);
    await click(i ? '参考下一页' : '下一页 (→)');
    await page.waitForFunction(([i, before]) =>
      document.querySelectorAll('iframe')[i]?.contentWindow.reader?.view?.lastLocation?.cfi !== before,
      [i, before]);
    return cfi(i);
  };
  const anchorVisible = (index, target) => page.locator('iframe').nth(index)
    .evaluate(async (frame, target) => await frame.contentWindow.__anxBookmark([target]) === target, target);

  const initial = await state(0);
  let expectedMainEnd = await cfi(0);
  assert.equal(initial.maxColumnCount, '0', 'new browser starts with saved automatic setting');
  assert.equal(initial.count, width > 1000 ? 2 : 1, 'wide standalone book uses its automatic spread');
  await open(false);
  const same = await waitState(2, 1, `${width}: same book parallel`);
  assert.deepEqual(same.map((x) => x.maxColumnCount), ['1', '1']);
  assert(same.every((x) => !x.spread), 'parallel panes render one column each');
  await shot('same-one-column');
  const mainBeforeReferenceTurn = await cfi(0);
  const sameReferencePosition = await turn(1);
  assert.equal(await cfi(0), mainBeforeReferenceTurn, 'same book reference turn does not move main');
  if (width === 1920) {
    await page.setViewportSize({ width: 3840, height: 1200 });
    await waitState(2, 1, 'resize while same book is parallel');
    await shot('same-resized-3840');
    await page.setViewportSize({ width, height: 1000 });
    await waitState(2, 1, 'restore 1920 while same book is parallel');
  }
  await click('结束并排阅读');
  await waitState(1, width > 1000 ? 2 : 1, 'close same book parallel');
  assert.equal((await state(0)).maxColumnCount, '0', 'closing parallel restores automatic setting');
  assert(await anchorVisible(0, mainBeforeReferenceTurn), 'closing same book keeps the main reading anchor visible');
  await open(false);
  assert.equal(await cfi(1), sameReferencePosition, 'same book reference position recovers');
  await click('结束并排阅读');

  await open(true);
  const different = await waitState(2, 1, `${width}: different books parallel`);
  assert(different.every((x) => !x.spread));
  const mainAtDifferentOpen = await cfi(0);
  const otherPosition = await turn(1);
  assert.equal(await cfi(0), mainAtDifferentOpen, 'other book reference turn does not move main');
  assert((await page.locator('iframe').nth(1).evaluate((f) =>
    f.contentWindow.reader.view.renderer.getContents()[0].doc.body.innerText)).includes('Wave'));
  await shot('different-one-column');
  await click('结束并排阅读');
  assert(await anchorVisible(0, mainAtDifferentOpen), 'closing different book keeps the main reading anchor visible');
  await open(true);
  assert.equal(await cfi(1), otherPosition, 'different book reference position recovers');
  await click('结束并排阅读');

  if (width === 1920) {
    await open(false);
    await click('排版与主题');
    await page.getByText('文字、边距与分栏', { exact: true }).click();
    await page.getByLabel('分栏', { exact: true }).selectOption('2');
    await waitState(2, 2, 'manual double column while parallel');
    assert.deepEqual((await Promise.all([state(0), state(1)])).map((x) => x.maxColumnCount), ['2', '2']);
    await delay(700);
    assert(patches.some((patch) => JSON.parse(patch.readStyle || '{}').maxColumnCount === 2), 'manual double column is saved');
    await shot('manual-double-column');
    await page.getByRole('button', { name: '关闭排版' }).click();
    await click('结束并排阅读');
    await waitState(1, 2, 'manual double column after close');
    const savedManual = await turn(0);
    expectedMainEnd = savedManual;
    await delay(1900);
    await page.reload();
    await ready(0);
    await waitState(1, 2, 'fresh page restores saved manual double column');
    assert.equal((await state(0)).maxColumnCount, '2');
    assert(await anchorVisible(0, savedManual), 'fresh page restores saved main position');
    await click('排版与主题');
    await page.getByText('文字、边距与分栏', { exact: true }).click();
    await page.getByLabel('分栏', { exact: true }).selectOption('0');
    await waitState(1, 2, 'automatic restored on wide main view');
    await delay(700);
    assert.equal((await state(0)).maxColumnCount, '0');
    await page.getByRole('button', { name: '关闭排版' }).click();
  }

  if (width === 390) {
    await open(true);
    const narrow = await waitState(2, 1, '390 narrow parallel');
    assert(narrow.every((x) => x.width > 100), 'narrow panes remain mounted and usable');
    await shot('narrow-parallel');
    await click('结束并排阅读');
    await waitState(1, 1, 'narrow standalone stays one column');
  }

  assert.equal(JSON.parse(values.readStyle || '{}').maxColumnCount ?? 0, 0, 'automatic preference remains saved after automatic parallel use');
  assert(await anchorVisible(0, expectedMainEnd), 'parallel operations and restoration preserve the main reading anchor');
}

export async function checkLegacyColumns({ page, ready, click, shot, width }) {
  assert.equal(width, 3840);
  await click('并排阅读');
  await page.getByRole('button', { name: /对照本书/ }).click();
  await page.waitForFunction(() => document.querySelectorAll('iframe').length === 2);
  await ready(1);
  await page.waitForFunction(() => [...document.querySelectorAll('iframe')].every((frame) => {
    const renderer = frame.contentWindow.reader?.view?.renderer;
    return renderer?.heads?.length === 2 && renderer.shadowRoot?.getElementById('top')?.classList.contains('spread');
  }));
  const states = await page.locator('iframe').evaluateAll((frames) => frames.map((frame) => {
    const renderer = frame.contentWindow.reader.view.renderer;
    return {
      columns: renderer.heads.length,
      maxColumnCount: renderer.getAttribute('max-column-count'),
      parallel: renderer.hasAttribute('parallel'),
      spread: renderer.shadowRoot.getElementById('top').classList.contains('spread'),
      width: frame.clientWidth,
    };
  }));
  assert.deepEqual(states.map((x) => x.columns), [2, 2]);
  assert.deepEqual(states.map((x) => x.maxColumnCount), ['0', '0']);
  assert(states.every((x) => !x.parallel && x.spread));
  await shot('legacy-four-columns');
  console.log(width, 'legacy split panes', JSON.stringify(states));
}

export async function checkFreshBrowserRecovery({ page, ready, click, cfi, makeFreshPage, width, values, patches, books }) {
  assert.equal(width, 1920);
  const rendererStyle = (target, index = 0) => target.locator('iframe').nth(index).evaluate((frame) => {
    const renderer = frame.contentWindow.reader.view.renderer;
    const body = renderer.getContents()[0].doc.body;
    return {
      count: renderer.heads.length,
      maxColumnCount: renderer.getAttribute('max-column-count'),
      fontSize: getComputedStyle(body).fontSize,
    };
  });
  const before = await rendererStyle(page);
  assert.equal(before.maxColumnCount, '0');
  assert.equal(before.count, 2);
  const start = await cfi(0);
  await click('排版与主题');
  const font = page.getByLabel('字号', { exact: true });
  const oldSize = await font.inputValue();
  await font.focus();
  await font.press('ArrowRight');
  await page.waitForFunction((oldSize) => {
    const input = document.querySelector('input[aria-label="字号"]');
    return input && input.value !== oldSize;
  }, oldSize);
  await delay(700);
  const savedFont = JSON.parse(values.readStyle || '{}').fontSize;
  assert.notEqual(savedFont, Number(oldSize), 'changed font size is saved to cloud reading settings');
  const changed = await rendererStyle(page);
  assert.notEqual(changed.fontSize, before.fontSize, 'font change reaches the reading frame');
  await page.getByRole('button', { name: '关闭排版' }).click();
  await click('下一页 (→)');
  await page.waitForFunction((before) =>
    document.querySelector('iframe')?.contentWindow.reader?.view?.lastLocation?.cfi !== before, start);
  await delay(1900);
  const savedPosition = books[0].lastReadPosition;
  assert(savedPosition && savedPosition !== start, 'main position is saved to cloud');
  const fresh = await makeFreshPage();
  try {
    const storage = await fresh.context().storageState();
    assert.deepEqual(storage.cookies, [], 'new browser context has no cookies');
    assert.deepEqual(storage.origins, [], 'new browser context has no site storage');
    await fresh.goto(new URL('/read/main', page.url()).href);
    await fresh.waitForFunction(() => document.querySelector('iframe')?.contentWindow.reader?.view?.lastLocation?.cfi);
    await delay(500);
    const restored = await rendererStyle(fresh);
    assert.equal(restored.maxColumnCount, '0', 'fresh browser reads cloud automatic setting');
    assert.equal(restored.count, 2, 'fresh browser recalculates automatic wide layout');
    assert.equal(restored.fontSize, changed.fontSize, 'fresh browser restores changed font size');
    assert(await fresh.locator('iframe').first().evaluate(async (frame, target) =>
      await frame.contentWindow.__anxBookmark([target]) === target, savedPosition), 'fresh browser restores cloud reading position');
    await fresh.screenshot({ path: `${process.env.EVIDENCE}/1920-fresh-browser-restored.png` });
    console.log(width, 'fresh browser restored', JSON.stringify({ savedFont, restored, savedPosition }));
  } finally {
    await fresh.close();
  }
  assert(patches.some((patch) => JSON.parse(patch.readStyle || '{}').fontSize === savedFont));
}

// EPUB_TAPS=1 node scripts/cloud_browser_epub_reference.mjs
import assert from 'node:assert/strict';
import { revealReaderToolbar } from './cloud_browser_reader_tools.mjs';
import { setTimeout as delay } from 'node:timers/promises';
import { makeEpub } from './cloud_browser_epub_fixture.mjs';
import { dragChapter } from './cloud_browser_reader_fixture.mjs';

// Narrow margins deliberately put some glyphs inside the page-turn strip.
export const settings = width => ({
  readStyle: JSON.stringify({ sideMargin: width >= 1920 ? 16 : 2, ...(width === 960 && { maxColumnCount: 1, columnThreshold: 1200 }) }),
});
export const book = makeEpub('Line', '<p><a id="link" href="https://example.invalid/path">Source</a></p>' +
  '<p>' + 'Silver waves glide over the quiet crossing. '.repeat(380) + '</p>');

// Find real words in the laid-out columns. Never inject a click through the bridge.
function targets(frame) {
  const view = frame.contentWindow.reader.view;
  const { doc } = view.renderer.getContents()[0];
  const outer = frame.getBoundingClientRect();
  const inner = doc.defaultView.frameElement.getBoundingClientRect();
  const text = doc.querySelector('p:last-of-type').firstChild;
  const range = doc.createRange();
  const words = [];
  for (const match of text.data.matchAll(/[a-zA-Z]+/g)) {
    range.setStart(text, match.index);
    range.setEnd(text, match.index + match[0].length);
    const r = range.getBoundingClientRect();
    const x = inner.left + r.left + r.width / 2, y = inner.top + r.top + r.height / 2;
    if (x > outer.width) break;
    if (x > 0 && y > 110 && y < outer.height - 70)
      words.push({ word: match[0], x: outer.left + x, y: outer.top + y, width: r.width });
  }
  function point(ratio) {
    const x = outer.left + outer.width * ratio, y = outer.top + outer.height / 2;
    return words.reduce((a, b) => Math.hypot(a.x - x, a.y - y) < Math.hypot(b.x - x, b.y - y) ? a : b);
  }
  range.selectNodeContents(text);
  const lineWidth = Math.max(...Array.from(range.getClientRects(), r => r.width));
  const link = doc.querySelector('#link')?.getBoundingClientRect();
  return { lineWidth, left: point(.19), right: point(.81), middle: point(.48), width: outer.width,
    edge: words.reduce((a, b) => a.x - a.width / 2 < b.x - b.width / 2 ? a : b),
    link: link && { x: outer.left + inner.left + link.left + 5, y: outer.top + inner.top + link.top + link.height / 2 },
    root: { x: outer.left, y: outer.top + outer.height * .5 },
  };
}

export async function check({ page, choose, click, shot, notes, writes, width, cfi }) {
  const frame = i => page.locator('iframe').nth(i);
  if (width >= 1920) return checkMargins({ page, width, click, shot, choose, frame, cfi });
  const main = await frame(0).evaluate(targets);
  console.log(width, main);
  assert.equal(main.lineWidth < main.width * .6, width === 1280, 'expected actual two-column or one-column layout');
  const original = await cfi(0);
  const button = name => page.getByRole('button', { name, exact: true });
  const point = (m, ratio) => ({ x: m.root.x + m.width * ratio, y: m.root.y });
  const reader = page.locator('.anx-reader-header');
  await page.evaluate(() => {
    Object.defineProperty(navigator, 'clipboard', {
      configurable: true, value: { writeText: async text => { window.copied = text; } },
    });
  });
  const copy = async expected => {
    await button('复制').click();
    assert.equal((await page.evaluate(() => window.copied)).trim(), expected);
    await button('复制').waitFor({ state: 'hidden' });
    await delay(120);
  };
  const changed = async (before, i = 0) => {
    await page.waitForFunction(([i, before]) =>
      document.querySelectorAll('iframe')[i].contentWindow.reader.view.lastLocation.cfi !== before, [i, before]);
    await delay(250);
  };
  const mouse = p => page.mouse.click(p.x, p.y);
  const stayed = async (label, i = 0, expected = original) => {
    await delay(550);
    assert.equal(await cfi(i), expected, label);
  };
  assert.equal(await page.locator('.reader-toolbar-handle').count(), 0);
  const word = async (pt, i = 0) => {
    await page.mouse.dblclick(pt.x, pt.y, { delay: 50 });
    await delay(700);
    const selected = await frame(i).evaluate(f =>
      f.contentWindow.reader.view.renderer.getContents()[0].doc.getSelection().toString().trim());
    assert.equal(selected, pt.word, 'browser retains the selected word');
    assert.equal(await button('复制').count(), 0, 'no selection menu on double-click');
    assert.equal(await page.evaluate(() => window.copied), undefined, 'no automatic copy');
    assert.equal(await page.getByRole('dialog').count(), 0);
  };
  const drag = p => dragChapter(page, p.x - p.width / 2 + 1, p.x + p.width / 2 - 1, p.y);
  await revealReaderToolbar(page);
  await shot('reader');
  await mouse(main.right);
  await mouse(main.left);
  await mouse(main.middle);
  await stayed('body and center cannot turn');

  await reader.waitFor({ state: 'hidden' });
  await mouse(main.middle);
  await stayed('center cannot show the toolbar');
  assert(!await reader.isVisible());
  await page.mouse.move(width / 2, 5);
  await reader.waitFor();
  await page.mouse.move(width / 2, main.root.y);
  await reader.waitFor({ state: 'hidden' });
  assert.equal(await cfi(0), original, 'toolbar does not move the page');
  const { left, right } = main;
  await word(right);
  if (width === 1280) {
    await frame(0).evaluate(f => {
      const doc = f.contentWindow.reader.view.renderer.getContents()[0].doc;
      doc.addEventListener('copy', e => {
        // Observe the browser shortcut without writing the system clipboard.
        f.copyEvent = doc.getSelection().toString().trim();
        e.preventDefault();
      }, { once: true });
      doc.defaultView.addEventListener('contextmenu', e => {
        setTimeout(() => { f.contextAllowed = !e.defaultPrevented; }, 0);
      }, { capture: true, once: true });
    });
    await page.keyboard.press('Control+c');
    assert.equal(await frame(0).evaluate(f => f.copyEvent), right.word, 'browser copy shortcut');
    await page.mouse.click(right.x, right.y, { button: 'right' });
    await delay(250);
    assert.equal(await frame(0).evaluate(f => f.contextAllowed), true, 'native right-click is not cancelled');
    assert.equal(await button('复制').count(), 0);
    await page.keyboard.press('Escape');
    await delay(150);
    await word(right);
    console.log(width, 'PASS browser copy shortcut and native right-click');
  }
  await mouse(main.link);
  await delay(250);
  assert.equal(await page.getByText('打开书中的外部链接？').count(), 0, 'link only dismisses selected text');
  await mouse(main.left);
  await word(main.middle);
  await page.mouse.click(width - 1, main.root.y);
  await page.mouse.move(width / 2, main.root.y);
  await stayed('first arrow click dismisses a native selection without turning');
  await mouse(main.right);
  await stayed('double-click has no reader action');
  await drag(left);
  await copy(left.word);
  await page.evaluate(() => { delete window.copied; });
  await stayed('drag copies a word');
  await mouse(main.link);
  await page.getByText('打开书中的外部链接？').waitFor();
  await button('取消').click();
  await stayed('link prompt');
  await drag(left);
  await button('标记').click();
  await page.waitForFunction(() =>
    document.querySelector('iframe').contentWindow.reader.view.renderer.getContents()[0].overlayer.element.childElementCount > 0);
  assert.equal(notes.at(-1).content.trim(), left.word);
  await delay(200);
  await mouse(left);
  await button('关闭想法面板').click();
  await stayed('clicking the highlight');
  await drag(right);
  await button('复制').waitFor();
  await mouse(point(main, 1 - 2 / main.width));
  await button('复制').waitFor({ state: 'hidden' });
  await stayed('an outside click only dismisses the selection');
  assert.deepEqual(writes, []);
  console.log(width, 'PASS body, center, double-click, drag, copy, link, toolbar, highlight, dismiss selection, no progress writes');

  const margin = await frame(0).evaluate(f => parseFloat(getComputedStyle(
    f.contentWindow.reader.view.renderer.getContents()[0].doc.documentElement).paddingRight));
  await page.mouse.click(width - margin * .8, main.root.y);
  await stayed('the inner half of a narrow margin is a buffer');
  await arrow(page, 0, 'right');
  await changed(original);
  const second = await cfi(0);
  const next = await frame(0).evaluate(targets);
  const glyph = next.edge.x - next.edge.width / 2 + 2;
  await page.mouse.click(glyph, next.edge.y);
  await stayed('mouse on a glyph near the edge', 0, second);
  await word(next.edge);
  await mouse(next.middle);
  await stayed('double click near left edge', 0, second);
  await arrow(page, 0, 'left');
  await changed(second);
  assert.equal(await cfi(0), original);
  await mouse(main.middle);
  await page.keyboard.press('ArrowRight');
  await changed(original);
  await page.keyboard.press('ArrowLeft');
  await changed(second);
  assert.equal(await cfi(0), original);
  console.log(width, 'PASS explicit arrows, narrow-margin text, keyboard');
  await page.mouse.move(main.middle.x, main.middle.y);
  await page.mouse.wheel(0, 100);
  await changed(original);
  assert.equal(await cfi(0), second);
  await page.mouse.wheel(0, -100);
  await changed(second);
  assert.equal(await cfi(0), original);
  await frame(0).evaluate(f => {
    const doc = f.contentWindow.reader.view.renderer.getContents()[0].doc;
    const fire = options => doc.body.dispatchEvent(new doc.defaultView.WheelEvent('wheel', {
      bubbles: true, cancelable: true, deltaY: 100, ...options,
    }));
    for (const options of [{ ctrlKey: true }, { metaKey: true }, { shiftKey: true }, { deltaX: 120 }])
      if (!fire(options)) throw Error('browser gesture consumed');
    for (const deltaY of [7, 16, 23, 35, 29, 21, 14, 8, 2]) fire({ deltaY });
  });
  await changed(original);
  await stayed('trackpad inertia turns once', 0, second);
  await page.mouse.wheel(0, -100);
  await changed(second);
  assert.equal(await cfi(0), original);
  console.log(width, 'PASS vertical wheel, trackpad burst, modified and horizontal scroll');

  if (width === 390) {
    await page.touchscreen.tap(width / 2, main.root.y);
    await page.touchscreen.tap(width * .88, main.root.y);
    await stayed('touching text never turns');
    await page.touchscreen.tap(width / 2, 8);
    await reader.waitFor();
    await page.getByTitle('下一页 (→)').tap();
    await changed(original);
    await page.getByTitle('上一页 (←)').tap();
    await changed(second);
    assert.equal(await cfi(0), original);
    await page.touchscreen.tap(width / 2, main.root.y);
    await reader.waitFor({ state: 'hidden' });
    await page.mouse.move(width - 1, main.root.y);
    const indicator = page.locator('[data-epub-main] .reader-edge-indicator[data-side]');
    await indicator.waitFor();
    await page.touchscreen.tap(width - 1, main.root.y);
    await changed(original);
    assert(await indicator.isHidden(), 'a touch under a mouse hover must clear the EPUB edge');
    assert.equal(await cfi(0), second);
    await page.touchscreen.tap(1, main.root.y);
    await changed(second);
    assert.equal(await cfi(0), original);
    console.log(width, 'PASS touch toolbar, side margins and body');
    if (page.context().browser().browserType().name() === 'chromium') {
      const session = await page.context().newCDPSession(page);
      const touch = (type, x) => session.send('Input.dispatchTouchEvent', {
        type, touchPoints: x == null ? [] : [{ x, y: main.root.y }],
      });
      try {
        await page.mouse.move(width - 1, main.root.y);
        await indicator.waitFor();
        await touch('touchStart', 315);
        await indicator.waitFor({ state: 'hidden' });
        for (let x = 285; x >= 45; x -= 30) await touch('touchMove', x);
        await touch('touchEnd');
        await changed(original);
        assert.equal(await cfi(0), second);
        console.log(width, 'PASS touch swipe moves exactly one page');
      } finally { await session.detach(); }
    }
  }

  await revealReaderToolbar(page);
  await choose(true);
  const reference = await frame(1).evaluate(targets);
  const here = await cfi(1);
  await mouse(reference.right);
  await stayed('reference text', 1, here);
  await word(reference.middle, 1);
  await mouse(reference.right);
  await stayed('reference center and double click', 1, here);
  assert.equal(await page.getByRole('dialog').count(), 0, 'no reference TOC on click');
  const primary = await cfi(0);
  await arrow(page, 1, 'right');
  await changed(here, 1);
  assert.equal(await cfi(0), primary);
  const refNext = await cfi(1);
  await mouse(reference.middle);
  await page.keyboard.press('ArrowLeft');
  await changed(refNext, 1);
  assert.equal(await cfi(0), primary);
  assert.equal(await cfi(1), here);
  await page.mouse.move(reference.middle.x, reference.middle.y);
  await page.mouse.wheel(0, 100);
  await changed(here, 1);
  assert.equal(await cfi(1), refNext);
  assert.equal(await cfi(0), primary);
  await page.mouse.wheel(0, -100);
  await changed(refNext, 1);
  assert.equal(await cfi(1), here);
  assert.equal(await cfi(0), primary);
  console.log(width, 'PASS wheel advances only the pane under the pointer');
  await revealReaderToolbar(page, 1);
  await click('参考目录');
  await page.getByRole('dialog').getByText('Second').waitFor();
  await page.keyboard.press('Escape');
  await page.getByRole('dialog').waitFor({ state: 'hidden' });
  await click('结束并排阅读');
  console.log(width, 'PASS independent reference pane, text, double-click, explicit TOC, arrow and keyboard');
}

async function arrow(page, index, side) {
  const box = await page.locator('iframe').nth(index).boundingBox();
  const x = box.x + (side === 'left' ? 1 : box.width - 1);
  const selector = index ? '[aria-label="参考阅读"]' : '[data-epub-main]';
  const arrow = page.locator(selector + ' .reader-edge-indicator[data-side="' + side + '"] svg:visible');
  for (const fraction of [.31, .70]) {
    const y = box.y + box.height * fraction;
    await page.mouse.move(x, y);
    await arrow.waitFor();
    assert.deepEqual(await arrow.evaluate((icon) => {
      const strip = getComputedStyle(icon.parentElement);
      return [strip.backgroundColor, strip.boxShadow, getComputedStyle(icon).filter];
    }), ['rgba(0, 0, 0, 0)', 'none', 'none'], 'only the arrow is painted over the paper');
    await page.waitForFunction(([selector, y]) => {
      const button = document.querySelector(selector + ' .reader-edge-indicator[data-side]');
      const rect = button && [...button.querySelectorAll('svg')].find(el => el.getBoundingClientRect().width)?.getBoundingClientRect();
      return rect && Math.abs(rect.y + rect.height / 2 - y) < 2;
    }, [selector, y]);
  }
  await page.mouse.click(x, box.y + box.height * .70);
}

// EPUB_TAPS=wide exercises the blank margins of the actual rendered chapter,
// including short lines and panels with independent coordinates.
async function checkMargins({ page, width, click, shot, choose, frame, cfi }) {
  const panel = async (i = 0) => frame(i).evaluate((f) => {
    const renderer = f.contentWindow.reader.view.renderer;
    const doc = renderer.getContents()[0].doc;
    const outer = f.getBoundingClientRect();
    const root = getComputedStyle(doc.documentElement);
    const body = getComputedStyle(doc.body);
    return {
      x: outer.x, y: outer.y + outer.height / 2, width: outer.width,
      left: parseFloat(root.paddingLeft), right: parseFloat(root.paddingRight),
      em: parseFloat(body.fontSize) + (parseFloat(body.letterSpacing) || 0),
      columns: renderer.heads?.length, page: renderer.page,
    };
  });
  const clickAt = (box, distance, right = false) =>
    page.mouse.click(box.x + (right ? box.width - distance : distance), box.y);
  const waitTurn = async (i, expected) => {
    await page.waitForFunction(([i, expected]) =>
      document.querySelectorAll('iframe')[i].contentWindow.reader.view.renderer.page === expected, [i, expected]);
    await delay(240);
    assert.equal((await panel(i)).page, expected, 'one turn per click');
  };
  const exercise = async (i, columns, label) => {
    const box = await panel(i);
    const original = await cfi(i);
    assert.equal(box.columns, columns);
    assert(box.right - 2.5 * box.em > 56, 'measurable page turn space beyond previous 56px limit');
    await clickAt(box, box.right - 2.5 * box.em, true);

    await waitTurn(i, box.page + 1);
    const after = await cfi(i);
    assert.notEqual(after, original);
    await clickAt(box, box.left - box.em);
    await delay(300);
    assert.equal(await cfi(i), after, 'left buffer');
    await arrow(page, i, 'left');
    await waitTurn(i, box.page);
    assert.equal(await cfi(i), original);
    await clickAt(box, box.right - box.em, true);
    await delay(300);
    assert.equal(await cfi(i), original, 'right buffer');
    console.log(width, 'PASS', label, JSON.stringify(box));
  };
  const header = page.locator('.anx-reader-header');

  if (width === 3840) {
    await page.emulateMedia({ colorScheme: 'dark' });
    await page.waitForFunction(() => document.documentElement.dataset.theme === 'dark');
    await delay(500);
  }
  const firstBox = await panel();
  const indicator = page.locator('[data-epub-main] .reader-edge-indicator[data-side]');
  await page.mouse.move(width - 1, firstBox.y);
  await indicator.waitFor();
  await shot('arrow');
  await page.mouse.move(1, firstBox.y);
  await indicator.waitFor({ state: 'hidden' });
  assert(await frame(0).evaluate(f => f.contentWindow.reader.view.renderer.atStart));
  console.log(width, 'PASS first-page disabled edge hidden, theme', await page.evaluate(() => document.documentElement.dataset.theme));
  await exercise(0, 2, 'two columns');
  const first = await cfi(0);
  const layout = await panel();
  const content = await frame(0).evaluate(targets);
  await page.mouse.click(layout.x + layout.left + 195, content.link.y);
  await delay(300);
  assert.equal(await cfi(0), first, 'short line should not expand the active area');
  await clickAt(layout, layout.width / 2);
  await delay(300);
  assert(!await header.isVisible());
  assert.equal(await cfi(0), first, 'the spine has no action');
  await shot('spread-margins');
  await click('排版与主题');
  await page.getByText('文字、边距与分栏', { exact: true }).click();
  await page.getByLabel('分栏', { exact: true }).selectOption('1');
  await page.getByLabel('字号', { exact: true }).press('ArrowRight');
  await page.getByLabel('左右边距', { exact: true }).press('ArrowRight');
  await page.getByRole('button', { name: '关闭排版' }).click();
  await delay(750);
  const single = await panel();
  assert(single.left > layout.left && single.em > layout.em, 'changed both margin and font');
  await exercise(0, 1, 'one column after resizing font and margins');
  await shot('single-margins');
  if (width === 3840) {
    await choose(true);

    const main = await cfi(0);
    await exercise(1, 1, 'right reference pane');
    assert.equal(await cfi(0), main, 'turn in reference leaves main untouched');
    const other = await cfi(1);
    await exercise(0, 1, 'left main pane');
    assert.equal(await cfi(1), other, 'turn in main leaves reference untouched');
    await click('结束并排阅读');
    await delay(500);
    if (page.context().browser().browserType().name() === 'chromium') {
      const session = await page.context().newCDPSession(page);
      try {
        await session.send('Emulation.setDeviceMetricsOverride', {
          width: 2560, height: 720, deviceScaleFactor: 1.5, mobile: false,
        });
        await delay(600);
        assert.equal(await page.evaluate(() => window.devicePixelRatio), 1.5);
        assert.equal((await panel()).width, 2560);
        await exercise(0, 1, '150% device scale and smaller CSS viewport');
      } finally { await session.detach(); }
    } else {
      await page.setViewportSize({ width: 2560, height: 720 });
      await delay(600);
      await exercise(0, 1, 'smaller CSS viewport');
    }
  } else {
    await revealReaderToolbar(page);
    const progress = page.getByRole('slider', { name: '阅读进度' });
    await progress.press('End');
    await page.waitForFunction(() => document.querySelector('iframe').contentWindow.reader.view.renderer.atEnd);
    await page.mouse.move(1, firstBox.y);
    await indicator.waitFor();
    await page.mouse.move(width - 1, firstBox.y);
    await indicator.waitFor({ state: 'hidden' });
    await progress.press('Home');
    await page.waitForFunction(() => document.querySelector('iframe').contentWindow.reader.view.renderer.atStart);
    console.log(width, 'PASS last-page disabled edge hidden, keyboard seek to end and back');
    await page.setViewportSize({ width: 3840, height: 1060 });
    await click('排版与主题');
    await page.getByRole('button', { name: '滚动', exact: true }).click();
    await page.getByRole('button', { name: '关闭排版' }).click();
    await delay(700);
    const box = await panel();
    assert(await frame(0).evaluate(f => f.contentWindow.reader.view.renderer.scrolled));
    const original = await cfi(0);
    await clickAt(box, 1400, true);
    await delay(350);
    assert.equal(await cfi(0), original, 'scrolling margins also stay passive');
    await page.mouse.move(box.width / 2, box.y);
    await page.mouse.wheel(0, 130);
    await delay(600);
    const scrollOffset = await frame(0).evaluate(f => f.contentWindow.reader.view.renderer.shadowRoot.querySelector('#container').scrollTop);
    assert(scrollOffset > 0 && scrollOffset < 400, 'scroll mode should scroll normally');
    console.log('PASS scrolling margins and natural wheel', scrollOffset);
  }
}

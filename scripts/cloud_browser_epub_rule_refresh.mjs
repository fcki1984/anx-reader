// REFERENCE_RULES=1 node scripts/cloud_browser_epub_reference.mjs
import assert from 'node:assert/strict';
import { setTimeout as delay } from 'node:timers/promises';
import { dragChapter } from './cloud_browser_reader_fixture.mjs';
import { makeEpub } from './cloud_browser_epub_fixture.mjs';

// A heading absent from the publisher's table of contents, followed by enough
// text to keep different nonzero CFIs visible in the two panes.
export const pairedBook = makeEpub(
  'Line',
  '<h1>Hidden bay</h1><p>a ' +
    Array.from({ length: 600 }, (_, i) => 'Line ' + i + '. The crossing was quiet, the waves were low.').join(' ') +
    '</p>',
);

export async function checkRuleRefresh({ page, ready, choose, click, shot, writes, width, cfi, turn, visible }) {
  if (width === 390) await page.evaluate(() => {
    const save = Storage.prototype.setItem;
    window.blockedReferenceWrites = 0;
    Storage.prototype.setItem = function (key, value) {
      if (key.includes('epub-reference:')) {
        window.blockedReferenceWrites++;
        throw new DOMException('Synthetic storage limit', 'QuotaExceededError');
      }
      return save.call(this, key, value);
    };
  });
  const saved = new Map();
  await page.route(/\/api\/reading-data\/replacements/, (route) => {
    const request = route.request();
    if (request.method() === 'GET') return route.fulfill({ json: { items: [...saved.values()] } });
    const id = new URL(request.url()).pathname.split('/').pop();
    const previous = saved.get(id);
    if (previous) assert.equal(request.headers()['x-anx-item-revision'], previous.revision);
    if (request.method() === 'DELETE') saved.delete(id);
    else {
      assert.equal(request.method(), 'PUT');
      saved.set(id, { id, revision: String(Number(previous?.revision ?? 0) + 1), data: request.postDataJSON().data });
    }
    return route.fulfill({ json: { ok: true, id } });
  });
  const button = (name) => page.getByRole('button', { name, exact: true });
  const frames = page.locator('iframe');
  const rememberFrames = () => page.evaluate(() => {
    window.testFrames = [...document.querySelectorAll('iframe')];
  });
  const changedFrames = () => page.evaluate(() =>
    [...document.querySelectorAll('iframe')].map((frame, i) => frame !== window.testFrames[i]),
  );
  const waitText = async (texts) => {
    await page.waitForFunction((texts) => texts.every((text, i) => {
      const reader = document.querySelectorAll('iframe')[i]?.contentWindow.reader;
      return reader?.view?.renderer?.getContents()[0]?.doc.body.innerText.includes(text);
    }), texts);
    await Promise.all([ready(0), ready(1)]);
  };
  const checkAnchors = async (expected, changed) => {
    assert.deepEqual(await changedFrames(), changed);
    for (const [i, anchor] of expected.entries()) {
      if (changed[i]) {
        const target = await frames.nth(i).evaluate((frame) =>
          JSON.parse(new URL(frame.src).searchParams.get('initialCfi')),
        );
        assert.equal(target, anchor, 'restored the deliberate CFI of pane ' + i);
      }
      if (await visible(i, anchor)) continue;
      // Chromium can put a collapsed space at the end of one page or the
      // start of the next. Require the exact CFI above and prove in the
      // rendered chapter that only whitespace precedes its first visible glyph.
      const boundary = await frames.nth(i).evaluate((frame, anchor) => {
        const view = frame.contentWindow.reader.view;
        const { index, anchor: resolve } = view.resolveCFI(anchor);
        const { doc } = view.renderer.getContents().find((item) => item.index === index);
        const target = resolve(doc);
        const shown = view.lastLocation.range;
        const node = target.startContainer;
        if (shown.startContainer !== node || node.nodeType !== Node.TEXT_NODE) return null;
        const first = doc.createRange();
        first.setStart(node, shown.startOffset);
        first.setEnd(node, shown.startOffset + 1);
        const rect = first.getBoundingClientRect();
        const inner = doc.defaultView.frameElement.getBoundingClientRect();
        return {
          gap: node.data.slice(target.startOffset, shown.startOffset),
          glyph: first.toString(),
          x: inner.left + rect.left + rect.width / 2,
          y: inner.top + rect.top + rect.height / 2,
          width: frame.clientWidth, height: frame.clientHeight, cfi: view.lastLocation.cfi,
        };
      }, anchor);
      console.log(width, 'check page-boundary glyph', i, anchor, boundary);
      assert.match(boundary?.gap ?? '', /^\s+$/u);
      assert.match(boundary.glyph, /\S/u);
      assert(boundary.x > 0 && boundary.x < boundary.width && boundary.y > 0 && boundary.y < boundary.height);
    }
  };
  const fromReference = async (word, replacement, global = false) => {
    const points = await frames.nth(1).evaluate((frame, word) => {
      const view = frame.contentWindow.reader.view;
      const { doc } = view.renderer.getContents()[0];
      const node = doc.querySelector('p').firstChild;
      const outer = frame.getBoundingClientRect();
      const inner = doc.defaultView.frameElement.getBoundingClientRect();
      for (let start = node.data.indexOf(word, view.lastLocation.range.startOffset);
        start >= 0; start = node.data.indexOf(word, start + 1)) {
        const range = doc.createRange();
        range.setStart(node, start);
        range.setEnd(node, start + word.length);
        const rect = range.getBoundingClientRect();
        const x = outer.left + inner.left + rect.left;
        const y = outer.top + inner.top + rect.top + rect.height / 2;
        if (range.getClientRects().length === 1 && x > outer.left && x + rect.width < outer.right &&
            y > outer.top + 26 && y < outer.bottom - 26) return { x, y, width: rect.width };
      }
      throw Error('No visible occurrence of ' + word);
    }, word);
    await dragChapter(page, points.x + 1, points.x + points.width - 1, points.y);
    const actions = page.getByRole('group', { name: '参考选文操作', exact: true });
    await actions.getByTitle('更多', { exact: true }).click();
    await actions.getByTitle('替换净化', { exact: true }).click();
    await button('替换选文').click();
    assert.equal(await page.getByPlaceholder('查找内容').inputValue(), word);
    if (global) await page.getByLabel('替换范围').selectOption('');
    else assert.notEqual(await page.getByLabel('替换范围').inputValue(), '');
    await page.getByPlaceholder('替换为，留空即移除').fill(replacement);
    await button('保存规则').click();
    await button('关闭参考书正文替换').waitFor({ state: 'hidden' });
  };
  const fromMain = async (word, replacement) => {
    await click('目录与书签');
    await button('正文替换').click();
    await button('新增替换').click();
    await page.getByPlaceholder('查找内容').fill(word);
    await page.getByPlaceholder('替换为，留空即移除').fill(replacement);
    await button('保存规则').click();
    await button('新增替换').waitFor();
    await button('返回目录').click();
    await button('关闭目录与书签').click();
  };
  const outline = async (apply, shared) => {
    const before = await Promise.all([cfi(0), cfi(1)]);
    await rememberFrames();
    await click('目录与书签');
    await button('调整目录').click();
    if (apply) {
      await button('预览目录').click();
      await button('应用到本书').click();
      await page.locator('aside').getByText('Hidden bay', { exact: true }).waitFor();
    } else await button('恢复原目录').click();
    await button('关闭目录与书签').click();
    const reference = page.getByRole('region', { name: '参考阅读' });
    await reference.getByText(shared && apply ? 'Hidden bay' : 'First', { exact: true }).last().waitFor();
    await click('参考目录');
    const dialog = page.getByRole('dialog', { name: '参考目录' });
    await dialog.getByText('First', { exact: true }).waitFor();
    assert.equal(await dialog.getByText('Hidden bay', { exact: true }).count(), Number(shared && apply));
    if (apply && shared) await shot('shared-outline');
    await button('关闭参考目录').click();
    assert.deepEqual(await changedFrames(), [false, false]);
    assert.deepEqual(await Promise.all([cfi(0), cfi(1)]), before);
  };

  const main = await turn(0);
  await delay(1750);
  await choose(false);
  const other = await turn(1);
  assert.notEqual(other, main);
  const same = [main, other];
  const progress = structuredClone(writes);
  await rememberFrames();
  await fromReference('Line', 'Lime');
  await waitText(['Lime', 'Lime']);
  await checkAnchors(same, [true, true]);
  await shot('reference-to-main');
  await rememberFrames();
  await fromMain('quiet', 'still');
  await waitText(['still', 'still']);
  await checkAnchors(same, [true, true]);
  console.log(width, 'PASS same book, two-way replacement and independent CFIs', same);
  await outline(true, true);
  await outline(false, true);
  console.log(width, 'PASS same edition applies and restores supplementary headings without a reload or jump');

  await click('结束并排阅读');
  await choose(true);
  const foreign = await turn(1);
  const different = [main, foreign];
  await rememberFrames();
  await fromReference('Wave', 'Wind');
  await waitText(['Lime', 'Wind']);
  await checkAnchors(different, [false, true]);
  await rememberFrames();
  await fromMain('waves', 'tides');
  await waitText(['tides', 'Wind']);
  await checkAnchors(different, [true, false]);
  await outline(true, false);
  await outline(false, false);
  console.log(width, 'PASS two books, local rules in either pane and supplementary headings leave the other pane alone');
  await rememberFrames();
  await fromReference('crossing', 'passage', true);
  await waitText(['passage', 'passage']);
  await checkAnchors(different, [true, true]);
  await shot('global');
  await rememberFrames();
  await click('目录与书签');
  await button('正文替换').click();
  await page.getByLabel('启用 crossing').locator('..').getByRole('button', { name: '编辑' }).click();
  await page.getByLabel('替换范围').selectOption({ label: '仅本书' });
  await page.getByPlaceholder('替换为，留空即移除').fill('sailing');
  await button('保存规则').click();
  await button('新增替换').waitFor();
  await button('返回目录').click();
  await button('关闭目录与书签').click();
  await waitText(['sailing', 'crossing']);
  await checkAnchors(different, [true, true]);
  await shot('narrowed');
  await delay(1600);
  assert.deepEqual(writes, progress);
  assert.equal(saved.size, 5);
  if (width === 390) assert(await page.evaluate(() => window.blockedReferenceWrites > 0));
  console.log(width, 'PASS global replacement then narrowing, both CFIs retained and no extra progress writes', different);
}

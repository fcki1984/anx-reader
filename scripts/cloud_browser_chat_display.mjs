// CHECK_DISPLAY=1 node scripts/cloud_browser_chat_drafts.mjs
import assert from 'node:assert/strict';
import { revealReaderToolbar } from './cloud_browser_reader_tools.mjs';
import { execFileSync } from 'node:child_process';
import { readFile } from 'node:fs/promises';
import { join } from 'node:path';

export async function checkDisplay({
  page,
  sessions,
  books,
  button,
  snap,
  url,
  root,
  changeGeneration,
  flush,
  notifyState,
}) {
  for (const session of sessions) {
    session.messages = Array.from({ length: 34 }, (_, i) => ({
      role: i % 2 ? 'assistant' : 'user',
      id: session.id + '-' + i,
      content: '第 ' + i + ' 条 ' + '对话内容只用来检查换行和接续。'.repeat(5),
    }));
  }
  sessions[0].messages[15].content = [
    '原文对齐样例',
    '',
    '~~~text',
    'A   B   C    ' + 'code  '.repeat(22),
    '1   2   3',
    '~~~',
    '',
    '| 左列 | 右列 |',
    '| :--- | ---: |',
    '| 前 | ' + '完整列值'.repeat(20) + ' |',
    '',
    '┌────────┐',
    '│    书  │',
    '└────────┘',
  ].join('\n');
  const row = (id) => page.locator('[data-chat-row="' + id + '"]');
  const firstIs = async (id) => {
    await page.waitForFunction((id) => {
      const el = document.querySelector('[data-chat-scroll]');
      return (
        el?.clientHeight &&
        [...el.querySelectorAll('[data-chat-row]')].find(
          (node) => node.getBoundingClientRect().bottom > el.getBoundingClientRect().top,
        )?.dataset.chatRow === id
      );
    }, id);
  };
  const atEnd = async (id) => {
    await row(id + '-33').waitFor();
    await page.waitForFunction(() => {
      const el = document.querySelector('[data-chat-scroll]');
      return el?.clientHeight && el.scrollHeight - el.scrollTop - el.clientHeight < 2;
    });
  };
  const move = async (id) => {
    await row(id).evaluate((node) => {
      const el = node.closest('[data-chat-scroll]');
      el.scrollTop +=
        node.getBoundingClientRect().top - el.getBoundingClientRect().top + node.offsetHeight * 0.29;
    });
    await button('回到最新消息').waitFor();
    await firstIs(id);
    await page.evaluate(
      () => new Promise((resolve) => requestAnimationFrame(() => requestAnimationFrame(resolve))),
    );
  };
  const select = async (id) => {
    await button('会话列表').click();
    await page.getByText('会话' + id, { exact: true }).click();
    await page.waitForURL('**/ai?session=' + id);
  };
  const size = async (id) =>
    row(id)
      .locator('[data-chat-answer] p')
      .first()
      .evaluate((el) => getComputedStyle(el).fontSize);
  // Global display preferences now live in Settings. Change them in a
  // second tab to keep the reader and its scroll anchor mounted.
  let editor;
  const settings = async () => {
    if (!editor) {
      editor = await page.context().newPage();
      await editor.goto(url + '/settings?section=ai&item=display');
    }
    await editor.bringToFront();
    await editor.getByRole('slider', { name: '会话字号' }).waitFor();
  };
  const backToChat = async () => {
    await flush(editor);
    await page.bringToFront();
    const expected = await editor.evaluate(async () => {
      const { cloudState } = await import('/src/api/cloudState.ts');
      const { libraryStorageKey } = await import('/src/api/client.ts');
      return cloudState.getItem(libraryStorageKey('chat.display'));
    });
    await notifyState(page);
    await page.waitForFunction(async (value) => {
      const { cloudState } = await import('/src/api/cloudState.ts');
      const { libraryStorageKey } = await import('/src/api/client.ts');
      return cloudState.getItem(libraryStorageKey('chat.display')) === value;
    }, expected);
    await page.evaluate(
      () => new Promise((resolve) => requestAnimationFrame(() => requestAnimationFrame(resolve))),
    );
  };
  const panel = (layout) => page.locator('aside[data-chat-layout="' + layout + '"]');
  const start = url + '/ai?session=a1';
  await page.goto(start);
  await atEnd('a1');
  assert.equal(await size('a1-7'), '16px');
  await move('a1-7');
  await select('a2');
  await atEnd('a2');
  await move('a2-11');
  await select('a1');
  await firstIs('a1-7');
  await settings();
  await editor.getByRole('slider', { name: '会话字号' }).press('End');
  await backToChat();
  await firstIs('a1-7');
  assert.equal(await size('a1-7'), '24px');
  await row('a1-7')
    .locator('[data-chat-answer] p')
    .first()
    .evaluate((el) => {
      const r = document.createRange();
      r.selectNodeContents(el);
      getSelection().removeAllRanges();
      getSelection().addRange(r);
    });
  await button('引用选中文字').click();
  await button('移除引用').waitFor();
  await page.reload();
  await firstIs('a1-7');
  assert.equal(await button('移除引用').count(), 0);
  assert.equal(await size('a1-7'), '24px');
  await snap('global-small');
  const append = async (session) => {
    session.revision++;
    const id = session.id + '-more';
    session.messages.push({ role: 'assistant', id, content: '另一窗口追加的答复。'.repeat(20) });
    await page.evaluate(() =>
      window.events.dispatchEvent(
        new MessageEvent('sync', {
          data: JSON.stringify({
            sourceDevice: 'another',
            seq: 4,
            changes: [{ type: 'ai_session.updated' }],
          }),
        }),
      ),
    );
    await row(id).waitFor();
  };
  await append(sessions[0]);
  await firstIs('a1-7');
  await page.setViewportSize({ width: 1152, height: 850 });
  await firstIs('a1-7');
  await page.getByTestId('ai-new-session-btn').waitFor();
  await settings();
  await editor.getByLabel('会话列表布局').selectOption('single');
  await backToChat();
  await button('会话列表').waitFor();
  await select('a2');
  await firstIs('a2-11');
  await button('回到最新消息').click();
  await atEnd('a2');
  await append(sessions[1]);
  await atEnd('a2');
  await select('a1');
  await firstIs('a1-7');
  await snap('global-wide');
  await page.setViewportSize({ width: 720, height: 840 });
  await settings();
  await editor.getByLabel('会话列表布局').selectOption('side');
  await backToChat();
  await page.getByTestId('ai-new-session-btn').waitFor();
  await firstIs('a1-7');
  // Simulate renderer output changing height without sending a turn.
  await page.locator('[data-chat-scroll] > div').evaluate((content) => {
    const stream = document.createElement('div');
    stream.dataset.chatRow = 'streaming';
    stream.style.height = '2000px';
    content.appendChild(stream);
  });
  await move('streaming');
  const relativeTop = () =>
    page
      .locator('[data-chat-scroll]')
      .evaluate(
        (el) =>
          el.querySelector('[data-chat-row]:last-child[data-test-live]').getBoundingClientRect().top -
          el.getBoundingClientRect().top,
      );
  await row('streaming').evaluate((node) => node.setAttribute('data-test-live', '1'));
  const anchor = await relativeTop();
  for (const [id, height] of [
    ['streaming', '4000px'],
    ['complete', '4060px'],
  ]) {
    await row('streaming').evaluate(
      (node, [id, height]) => {
        node.dataset.chatRow = id;
        node.style.height = height;
      },
      [id, height],
    );
    await page.evaluate(
      () => new Promise((resolve) => requestAnimationFrame(() => requestAnimationFrame(resolve))),
    );
    assert(Math.abs((await relativeTop()) - anchor) < 2);
  }
  await move('a1-7');
  await row('complete').evaluate((node) => node.remove());
  console.log(
    'PASS side-by-side at 720px, remote append while reading and at tail, synthetic streaming row growth and completion',
  );
  console.log(
    'PASS global per-conversation anchors, tail, font 16/24, reload, list layout, nonpersistent quote',
  );
  await page.setViewportSize({ width: 390, height: 844 });
  await page.goto(url + '/read/a');
  await revealReaderToolbar(page);
  await page.getByTestId('epub-ai-btn').click();
  await panel('popup').waitFor();
  const picker = page.getByLabel('本书对话');
  await picker.selectOption('a1');
  await firstIs('a1-7');
  assert.equal(await size('a1-7'), '24px');
  await move('a1-13');
  await snap('epub-popup');
  const sameFrame = await page.locator('[data-epub-reader] iframe').elementHandle();
  const chat = page.locator('.anx-book-chat');
  const expand = async () => {
    await button('展开书内对话').click();
    await button('收起书内对话').waitFor();
    const box = await chat.boundingBox();
    assert.equal(box.width, page.viewportSize().width);
    assert.equal(box.height, page.viewportSize().height);
    assert(
      await chat.evaluate((el) =>
        [
          [12, 12],
          [innerWidth - 12, 12],
          [32, innerHeight - 24],
        ].every(([x, y]) => el.contains(document.elementFromPoint(x, y))),
      ),
      'expanded chat must cover the real book, including its toolbar and footer',
    );
  };
  await expand();
  await firstIs('a1-13');
  await button('减小会话字号').click();
  assert.equal(await size('a1-13'), '23px');
  await snap('epub-full');
  await page.keyboard.press('Escape');
  await button('展开书内对话').waitFor();
  await firstIs('a1-13');
  await page.setViewportSize({ width: 320, height: 640 });
  await expand();
  assert(await chat.evaluate((el) => el.scrollWidth <= el.clientWidth));
  const block = row('a1-15');
  const blocks = block.locator('.anx-chat-code > pre, .anx-book-block > .anx-book-block-scroll');
  assert.equal(await blocks.count(), 3);
  assert(await blocks.nth(0).evaluate((el) => el.scrollWidth <= el.clientWidth && getComputedStyle(el).whiteSpace === 'pre-wrap'));
  assert(await blocks.nth(1).evaluate((el) => el.scrollWidth > el.clientWidth));
  assert.equal(await blocks.nth(2).innerText(), '┌────────┐\n│    书  │\n└────────┘');
  for (const [index, title] of ['代码或字符图', '表格', '字符图'].entries()) {
    await block.getByRole('button', { name: '展开' + title, exact: true }).click();
    const dialog = page.getByRole('dialog', { name: title, exact: true });
    await dialog.waitFor();
    assert.equal((await dialog.boundingBox()).width, 320);
    assert.equal(
      await dialog.locator(index === 0 ? 'pre' : '.anx-book-block-scroll').innerText(),
      await blocks.nth(index).innerText(),
    );
    if (index === 1) await snap('table-full');
    await page.keyboard.press('Escape');
    await dialog.waitFor({ state: 'hidden' });
    await button('收起书内对话').waitFor();
  }
  await move('a1-13');
  await button('增大会话字号').click();
  await button('收起书内对话').click();
  await firstIs('a1-13');
  await flush(page);
  await notifyState(editor);
  console.log(
    'PASS 320/390 full-screen chat, shared text sizing, independent wide code, table and text diagram with nested Escape',
  );
  await page.setViewportSize({ width: 1152, height: 850 });
  await panel('right').waitFor();
  await firstIs('a1-13');
  assert.equal((await panel('right').boundingBox()).width, 380);
  const resize = async (label, dx, dy) => {
    const handle = page.getByRole('separator', { name: label });
    const box = await handle.boundingBox();
    const x = box.x + box.width / 2,
      y = box.y + box.height / 2;
    await page.mouse.move(x, y);
    await page.mouse.down();
    await page.mouse.move(x + dx, y + dy, { steps: 6 });
    await page.mouse.up();
    await firstIs('a1-13');
    await flush(page);
    await notifyState(editor);
  };
  const bookFrame = page.locator('[data-epub-reader] iframe').first();
  const cfi = () => bookFrame.evaluate((frame) => frame.contentWindow.reader.view.lastLocation?.cfi);
  await page.waitForFunction(
    () => document.querySelector('[data-epub-reader] iframe')?.contentWindow.reader?.view?.lastLocation?.cfi,
  );
  const beginning = await cfi();
  await bookFrame.evaluate(async (frame) => frame.contentWindow.reader.view.goTo('b.xhtml'));
  await page.waitForFunction(
    (before) =>
      document.querySelector('[data-epub-reader] iframe').contentWindow.reader.view.lastLocation?.cfi !==
      before,
    beginning,
  );
  const chapterStart = await cfi();
  assert(await bookFrame.evaluate(async (frame) => frame.contentWindow.reader.view.goToFraction(0.73)));
  const saved = await cfi();
  assert.notEqual(saved, chapterStart);
  const bookVisible = () =>
    page.waitForFunction(async (target) => {
      const frame = document.querySelector('[data-epub-reader] iframe');
      return (await frame.contentWindow.__anxBookmark([target])) === target;
    }, saved);
  const draft = page.getByTestId('inbook-ai-input');
  await draft.fill('宽度调整中的合成草稿');
  await resize('调整书内对话宽度', -80, 0);
  assert.equal((await panel('right').boundingBox()).width, 460);
  await bookVisible();
  await expand();
  await firstIs('a1-13');
  await chat.locator('[data-chat-scroll]').click({ position: { x: 9, y: 20 } });
  await page.keyboard.press('ArrowRight');
  await page.evaluate(
    () => new Promise((resolve) => requestAnimationFrame(() => requestAnimationFrame(resolve))),
  );
  await button('收起书内对话').click();
  assert.equal((await panel('right').boundingBox()).width, 460);
  await bookVisible();
  assert.equal(await draft.inputValue(), '宽度调整中的合成草稿');
  await settings();
  await editor.getByRole('button', { name: '恢复自动宽度' }).click();
  await backToChat();
  assert.equal((await panel('right').boundingBox()).width, 380);
  await settings();
  await editor.getByLabel('书内对话显示模式').selectOption('split');
  await editor.getByRole('slider', { name: '分屏宽度' }).press('ArrowRight');
  await backToChat();
  const manual = Number(await editor.getByRole('slider', { name: '分屏宽度' }).inputValue());
  assert.equal((await panel('right').boundingBox()).width, manual);
  await page.getByRole('separator', { name: '调整书内对话宽度' }).press('ArrowLeft');
  assert.equal((await panel('right').boundingBox()).width, manual + 10);
  await flush(page);
  await notifyState(editor);
  await firstIs('a1-13');
  await snap('epub-right');
  await settings();
  await editor.getByLabel('面板位置').selectOption('bottom');
  await editor.getByRole('slider', { name: '分屏高度' }).press('ArrowRight');
  await backToChat();
  await firstIs('a1-13');
  assert.equal((await panel('bottom').boundingBox()).height, 410);
  await resize('调整书内对话高度', 0, -50);
  assert.equal((await panel('bottom').boundingBox()).height, 460);
  await bookVisible();
  assert.equal(await draft.inputValue(), '宽度调整中的合成草稿');
  assert(await sameFrame.evaluate((el) => el.isConnected));
  console.log(
    'PASS right and bottom separator drags preserve the passage at 73% in chapter two, same book frame, conversation anchor and unsent question',
  );
  await draft.fill('');
  await snap('epub-bottom');
  await picker.selectOption('a2');
  await atEnd('a2');
  await picker.selectOption('a1');
  await firstIs('a1-13');
  await button('关闭书内 AI 对话').click();
  await revealReaderToolbar(page);
  await page.getByTestId('epub-ai-btn').click();
  await firstIs('a1-13');
  console.log(
    'PASS global to EPUB, adaptive popup, right width, bottom height, per-thread anchors through close/reopen',
  );
  const pdf = join(root, 'sample.pdf');
  execFileSync('dart', ['server/test/pdf_fixture.dart', pdf]);
  const data = await readFile(pdf);
  await page.route(url + '/api/**/*.pdf*', (route) =>
    route.fulfill({ contentType: 'application/pdf', body: data }),
  );
  Object.assign(books[1], { format: 'pdf', filePath: 'book.pdf' });
  await page.goto(url + '/read/b');
  await page.locator('[data-pdf-page] canvas').first().waitFor();
  await revealReaderToolbar(page);
  await page.getByTitle('书内 AI 对话', { exact: true }).click();
  await panel('bottom').waitFor();
  await picker.selectOption('b1');
  await atEnd('b1');
  await move('b1-9');
  await expand();
  await firstIs('b1-9');
  await button('收起书内对话').click();
  await firstIs('b1-9');
  await snap('pdf-bottom');
  await settings();
  await editor.getByLabel('书内对话显示模式').selectOption('popup');
  await backToChat();
  await page.setViewportSize({ width: 390, height: 844 });
  await panel('popup').waitFor();
  await firstIs('b1-9');
  await expand();
  await firstIs('b1-9');
  await page.keyboard.press('Escape');
  await firstIs('b1-9');
  await snap('pdf-popup');
  await page.goto(start);
  await firstIs('a1-13');
  await flush(page);
  const anchors = await page.evaluate(async () => {
    const { requestJson, currentDeviceId } = await import('/src/api/client.ts');
    const { readingTab } = await import('/src/api/readingOutbox.ts');
    const { entries } = await requestJson('/api/web/state', {
      headers: { 'X-Anx-Device': currentDeviceId(), 'X-Anx-Tab': readingTab },
    });
    return Object.entries(entries)
      .filter(([k]) => k.startsWith('chat.position.'))
      .map(([, v]) => JSON.parse(v));
  });
  assert.equal(
    await page.evaluate(() => Object.keys(sessionStorage).some((k) => k.includes('chat.position.'))),
    false,
  );
  assert(anchors.some(({ id }) => id === 'a1-13'));
  assert(anchors.some(({ id }) => id === 'b1-9'));
  assert(!anchors.some(({ id }) => id.startsWith('a2-')));
  assert(!JSON.stringify(anchors).includes('对话内容'));
  await editor.close();
  changeGeneration();
  await page.reload();
  await atEnd('a1');
  assert.equal(await size('a1-7'), '16px');
  console.log(
    'PASS PDF inherited layout and popup, returned to EPUB chat anchor globally, generation isolation',
  );
}

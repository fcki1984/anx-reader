// CHECK_CHAT_UI=1 [CHECK_CHAT_TOUCH=1] node scripts/cloud_browser_chat_drafts.mjs
// The parent supplies a disposable local browser and intercepts every API.
import assert from 'node:assert/strict';
import { revealReaderToolbar } from './cloud_browser_reader_tools.mjs';

export async function checkChatUi({ page, sessions, button, snap, url, blank, expectText, touch }) {
  Object.assign(sessions[0].messages[1], {
    model: 'picture',
    usage: { inputTokens: 40, outputTokens: 20, cacheReadTokens: 10 },
  });
  sessions[1].messages[1].content = [
    '一段可以选择的回答。'.repeat(12),
    '~~~text\n' + 'long_code()'.repeat(48) + '\n~~~',
    '| 列一 | 列二 |\n| --- | --- |\n| 甲 | 乙 |',
    '末行文字不会被遮住。',
  ].join('\n\n');
  const activate = (loc) => (touch ? loc.tap() : loc.click());
  const ui = touch ? 'touch' : 'mouse';
  const measure = async (item) =>
    item.evaluate((element) => {
      const bubble = element.querySelector('[data-chat-bubble]').getBoundingClientRect();
      const paragraph = element.querySelector('p:last-of-type').getBoundingClientRect();
      const menu = element.querySelector('.anx-message-actions');
      const trigger = menu.querySelector('summary').getBoundingClientRect();
      const row = element.getBoundingClientRect();
      return {
        menuGap: element.dataset.chatRole === 'assistant'
          ? trigger.top - bubble.bottom
          : trigger.left - element.querySelector('.anx-chat-column').getBoundingClientRect().right,
        endGap: row.right - trigger.right,
        top: paragraph.top - bubble.top,
        bottom: bubble.bottom - paragraph.bottom,
        rect: [bubble.x, bubble.y, bubble.width, bubble.height],
        visible: getComputedStyle(menu).opacity === '1',
        hit: menu.contains(
          document.elementFromPoint(trigger.x + trigger.width / 2, trigger.y + trigger.height / 2),
        ),
      };
    });
  const action = async (role, book = false) => {
    const item = page.locator('[data-chat-role="' + role + '"]');
    const summary = item.locator('.anx-message-actions > summary');
    const panel = item.locator('.anx-message-actions > .anx-chat-menu-panel');
    await item.locator('p').first().waitFor();
    await page.mouse.move(1, 1);
    // Measure after the reader's opening transition, before hovering the row.
    await item.scrollIntoViewIfNeeded();
    await (await item.elementHandle()).waitForElementState('stable');
    const before = await measure(item);
    assert(before.top <= 12 && before.bottom <= 12, JSON.stringify(before));
    assert(before.menuGap >= 0 && before.menuGap <= 8, 'actions belong beside the question or immediately below the answer');
    if (role === 'user') assert(Math.abs(before.endGap) <= 1, 'keep the question right-aligned');
    assert.equal(before.visible, touch);
    assert.equal(before.hit, touch);
    if (!touch) {
      await item.locator('[data-chat-bubble]').hover();
      const hovered = await measure(item);
      assert(hovered.hit && hovered.visible);
      assert.deepEqual(hovered.rect, before.rect);
    }
    if (role === 'user') await snap(ui + (book ? '-book-question' : '-global-question'));
    if (!touch) {
      await page.mouse.move(1, 1);
      await summary.focus();
      assert((await measure(item)).visible);
      await summary.press('Enter');
    } else await activate(summary);
    await panel.waitFor();
    if (role === 'user') await panel.getByText('编辑并重发').waitFor();
    assert.deepEqual((await measure(item)).rect, before.rect);
    const overlap = await panel.evaluate((node) => {
      const area = node.getBoundingClientRect();
      const bubble = node
        .closest('[data-chat-row]')
        .querySelector('[data-chat-bubble]')
        .getBoundingClientRect();
      return (
        area.left < bubble.right &&
        area.right > bubble.left &&
        area.top < bubble.bottom &&
        area.bottom > bubble.top
      );
    });
    assert.equal(overlap, false);
    if (!touch) {
      await page.keyboard.press('Escape');
      assert(await summary.evaluate((el) => document.activeElement === el));
    } else await activate(summary);
    await panel.waitFor({ state: 'hidden' });
    if (role === 'assistant') {
      await activate(item.getByRole('button', { name: '整条回答用量' }));
      const usage = page.getByRole('group', { name: '整条回答的用量' });
      await usage.waitFor();
      assert.deepEqual(await usage.locator('div').allTextContents(), [
        'input_tokens:40', 'output_tokens:20', 'total_tokens:—', 'cached_tokens:10', 'reasoning_tokens:—',
      ]);
      await snap(ui + (book ? '-book-usage' : '-global-usage'));
      await page.keyboard.press('Escape');
      await usage.waitFor({ state: 'hidden' });
      await item.getByRole('button', { name: '整条回答用量' }).waitFor();
    }
    console.log(
      'PASS',
      ui,
      role,
      'gap',
      before.top,
      before.bottom,
      'stable, no overlay or invisible action hit',
    );
  };
  const existing = async (book) => {
    const input = page.getByTestId(book ? 'inbook-ai-input' : 'ai-chat-input');
    await input.fill('原会话续稿');
    for (const enabled of [false, true]) {
      await activate(page.locator('summary[aria-label="会话菜单"]'));
      await activate(page.getByRole('link', { name: 'AI 会话设置', exact: true }));
      const option = page.getByRole('switch', { name: '在回答消息中渲染 Markdown' });
      await option.waitFor();
      assert.equal(await option.isChecked(), !enabled);
      await activate(option);
      await activate(button('返回对话'));
      await expectText(input, '原会话续稿');
      await page.locator('[data-chat-answer] ' + (enabled ? '.anx-reading-markdown' : '.anx-chat-raw')).waitFor();
    }
    const menu = page.locator('summary[aria-label="联网搜索"]');
    await activate(menu);
    await page.getByRole('checkbox', { name: '允许联网搜索' }).check();
    await activate(page.getByRole('link', { name: '设置联网搜索执行方式' }));
    await page.getByRole('dialog', { name: '对话所需设置' }).waitFor();
    await page.goBack();
    await expectText(input, '原会话续稿');
    if (book) assert.equal(await page.getByLabel('本书对话').inputValue(), 'a1');
    else assert(page.url().endsWith('/ai?session=a1'));
    await page.getByText('回答a1', { exact: true }).waitFor();
    assert.equal(await menu.getAttribute('data-enabled'), 'true');
    if (!await button('恢复云库默认').isVisible()) await activate(menu);
    await activate(button('恢复云库默认'));
    assert.equal(await menu.getAttribute('data-enabled'), 'false');
    await activate(menu);
    await input.fill('');
  };
  if (!touch) await page.setViewportSize({ width: 1160, height: 830 });
  await page.goto(url + '/ai?session=a1');
  await action('user');
  await action('assistant');
  await existing(false);
  if (touch) await activate(button('会话列表'));
  assert.equal(await button('清理普通对话').count(), 0);
  const entry = page.locator('[data-chat-session="a2"]');
  await entry.waitFor();
  assert.equal(await entry.locator('button').count(), 2);
  await activate(button('管理会话 会话a2'));
  const management = page.getByRole('dialog', { name: '更多操作' });
  await management.getByRole('button', { name: '删除' }).waitFor();
  assert(page.url().endsWith('?session=a1'));
  await activate(management.getByRole('button', { name: '关闭更多' }));
  await management.waitFor({ state: 'hidden' });
  assert.equal(await entry.locator('button').count(), 2);
  await activate(entry.getByText('会话a2', { exact: true }));
  await page.waitForURL('**/ai?session=a2');
  await page.setViewportSize({ width: 320, height: 690 });
  const answer = page.locator('[data-chat-answer]');
  await answer.locator('table').waitFor();
  assert(await answer.locator('pre').evaluate((node) => node.scrollWidth <= node.clientWidth));
  const longMenu = page.locator('summary[aria-label="回答操作"]');
  if (touch) await longMenu.tap();
  else await longMenu.press('Enter');
  const longPanel = page.locator('.anx-message-actions[open] > .anx-chat-menu-panel');
  await longPanel.waitFor();
  assert(
    await longPanel.evaluate((node) => {
      const bounds = node.getBoundingClientRect();
      const text = node
        .closest('[data-chat-row]')
        .querySelector('[data-chat-answer] p:last-child')
        .getBoundingClientRect();
      return (
        bounds.top >= text.bottom ||
        bounds.bottom <= text.top ||
        bounds.left >= text.right ||
        bounds.right <= text.left
      );
    }),
  );
  await page.keyboard.press('Escape');
  await longPanel.waitFor({ state: 'hidden' });
  await answer
    .locator('p')
    .last()
    .evaluate((el) => {
      const r = document.createRange();
      r.selectNodeContents(el);
      getSelection().removeAllRanges();
      getSelection().addRange(r);
    });
  await button('引用选中文字').click();
  await button('移除引用').waitFor();
  await snap(ui + '-markdown');
  await blank();
  const validate = async (book) => {
    const input = page.getByTestId(book ? 'inbook-ai-input' : 'ai-chat-input');
    const submit = page.getByTestId(book ? 'inbook-ai-send-btn' : 'ai-chat-send-btn');
    const draft = (book ? '书内' : '全局') + '待发送的原稿';
    const picker = page.getByTestId('chat-model-select');
    const alert = page.getByRole('alert').filter({ has: page.getByRole('link', { name: '去设置' }) });
    await input.fill(draft);
    await input.evaluate((node) => {
      window.savedComposer = node;
    });
    const restore = async (target, back) => {
      const link = alert.getByRole('link', { name: '去设置' });
      await activate(link);
      await page.waitForURL('**/settings?section=ai&item=' + target);
      const dialog = page.getByRole('dialog', { name: '对话所需设置' });
      await dialog.waitFor();
      await button('返回对话').waitFor();
      await snap(ui + (book ? '-book-' : '-global-') + target);
      if (back === 'browser') await page.goBack();
      else if (back === 'escape') await page.keyboard.press('Escape');
      else await activate(button('返回对话'));
      await dialog.waitFor({ state: 'detached' });
      assert(await input.evaluate((node) => node === window.savedComposer));
      await expectText(input, draft);
    };
    const webMenu = page.locator('summary[aria-label="联网搜索"]');
    await activate(webMenu);
    await page.getByRole('checkbox', { name: '允许联网搜索' }).check();
    await activate(webMenu);
    await activate(submit);
    await alert.getByText(/指定的联网搜索子代理不可用/).waitFor();
    await snap(ui + (book ? '-book-web' : '-global-web'));
    await page.setViewportSize({ width: 320, height: 390 });
    await page.evaluate(() => new Promise((resolve) => requestAnimationFrame(() => requestAnimationFrame(resolve))));
    await snap(ui + (book ? '-book-small' : '-global-small'));
    for (const field of [input, submit, alert.getByRole('link', { name: '去设置' })]) {
      assert(await field.evaluate((el) => {
        const r = el.getBoundingClientRect();
        return el.contains(document.elementFromPoint(r.left + r.width / 2, r.top + r.height / 2));
      }), 'small viewport must keep the composer and problem actions reachable');
    }
    await page.setViewportSize({ width: 320, height: 690 });
    await restore('webAgent', book ? 'arrow' : 'browser');
    assert.equal(await webMenu.getAttribute('data-enabled'), 'true');
    await activate(alert.getByRole('button', { name: '关闭本会话联网' }));
    assert.equal(await webMenu.getAttribute('data-enabled'), 'false');
    await picker.selectOption({ label: 'gpt-3.5-turbo' });
    await page.getByLabel('选择对话附图').setInputFiles({
      name: 'image.png',
      mimeType: 'image/png',
      buffer: Buffer.from(
        'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNk+M/wHwAF/gL+X2NDWQAAAABJRU5ErkJggg==',
        'base64',
      ),
    });
    await page.getByAltText('待发送的图片').waitFor();
    await activate(submit);
    await alert.getByText(/当前模型无法处理图片/).waitFor();
    await restore('models', book ? 'browser' : 'escape');
    await page.getByAltText('待发送的图片').waitFor();
    assert.equal(await picker.locator('option:checked').innerText(), 'gpt-3.5-turbo');
    await activate(alert.getByRole('button', { name: '移除附图' }));
    await alert.waitFor({ state: 'detached' });
    await expectText(input, draft);
    console.log(
      'PASS',
      ui,
      book ? 'book' : 'global',
      'first-turn blockers, settings return, same draft, model, image and search grant',
    );
  };
  await validate(false);
  await page.goto(url + '/read/a');
  await page.waitForFunction(
    () => document.querySelector('iframe')?.contentWindow.reader?.view?.lastLocation?.cfi,
  );
  await revealReaderToolbar(page);
  await activate(page.getByTestId('epub-ai-btn'));
  await page.getByLabel('本书对话').selectOption('a1');
  // In WebKit the first vertical scrollbar takes a layout pass of its own.
  // Let the reader restore the final width and tail before moving to the question.
  await page.waitForFunction(() => {
    const box = document.querySelector('[data-chat-scroll=book]');
    return box?.querySelector('[data-chat-answer]') && box.scrollWidth <= box.clientWidth + 1 &&
      box.scrollHeight - box.clientHeight - box.scrollTop < 2;
  });
  await action('user', true);
  await action('assistant', true);
  await existing(true);
  await page.getByLabel('本书对话').selectOption('');
  await validate(true);
  for (const [item, selector] of [
    ['roles', 'section[aria-label="管理伴读角色"]'],
    ['manageSkills', 'section[aria-label="技能管理"]'],
    ['memory', 'section[aria-label="管理个人记忆"]'],
    ['sessions', '[data-chat-session="a1"]'],
  ]) {
    await page.goto(url + '/settings?section=ai&item=' + item);
    await page.locator(selector).waitFor();
    assert.equal(await page.getByTestId('ai-chat-input').count(), 0);
    if (item === 'sessions') await button('清理普通对话').waitFor();
    if (item === 'roles') assert.equal(await page.getByLabel('默认伴读角色').count(), 1);
    await snap(ui + '-settings-' + item);
  }
  console.log('PASS', ui, 'management pages are in Settings');
}

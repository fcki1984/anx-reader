// CHECK_REPLY_FORMAT=1 [CHECK_CHAT_TOUCH=1] node scripts/cloud_browser_chat_drafts.mjs
// Each run uses the parent's temporary local browser, in-memory cloud and intercepted API.
import assert from 'node:assert/strict';

export async function checkReplyFormat({ page, sessions, snap, url, flush, touch }) {
  const activate = locator => touch ? locator.tap() : locator.click();
  const ui = touch ? 'touch' : 'mouse';
  const lines = [
    '~~~~markdown filename="长篇翻译项目手册.md"',
    '# 长篇翻译项目手册',
    '## 一、先试译，再统一术语',
    '选用一段同时含有 **专名** 和注释的文字。',
    '## 二、逐章核对',
    '先统一同一作品的书名，再检查每处引文对应的脚注。'.repeat(10),
    '## 三、交稿',
    '交付译稿、术语表和未决问题清单。',
    '~~~~',
    '',
    '## 如何保持译名一致',
    '试译时先确定**统一译名**，后续章节都查同一份术语表。',
    '```javascript',
    'const term = "Werktitel"',
    'const title = "书名"',
    '```',
    '![不要加载](https://never.invalid/example.png)',
  ];
  const [user, answer] = sessions[0].messages;
  user.content = '帮我整理一份**长篇翻译手册**，举个术语示例。';
  Object.assign(answer, {
    model: 'gpt-6.3-astra',
    content: lines.join('\n'),
    usage: {
      inputTokens: 741057, outputTokens: 1098, totalTokens: 742155,
      cacheReadTokens: 643798, reasoningTokens: 36, requestCount: 2,
      firstTokenMs: 2880, elapsedMs: 264500,
      requests: [{ request: 1, inputTokens: 300000 }, { request: 2, inputTokens: 441057 }],
      compaction: {
        decisions: [{ stage: 'before', action: 'deferred', reason: 'warm' }],
        toolCompaction: { covered: 7, retained: 2, requests: 2 },
      },
    },
    toolSteps: [
      { name: 'assistant_progress', text: '我先核对两次翻译时的笔记，再整理成一份手册。', status: 'success' },
      { name: 'search_book', status: 'success', returned: 1,
        details: [{ kind: 'passage', chapter: '第三节', bookTitle: '翻译笔记', excerpt: '**统一译名**' }] },
      { name: 'search_notes', status: 'success', returned: 2 },
      { name: 'read_chapter', status: 'success', characters: 567 },
      { name: 'calculator', status: 'success', expression: '44+7', result: 51 },
    ],
    citations: [{ index: 1, bookKey: 'a', bookTitle: '翻译笔记', chapter: '第三节',
      locator: 'epubcfi(/6/4)', excerpt: '**统一译名**\n同一作品在译稿、目录和脚注中使用相同的译名。' }],
  });
  const button = name => page.getByRole('button', { name, exact: true });
  const go = () => page.goto(url + '/ai?session=a1');
  const settings = () => page.goto(url + '/settings?section=ai&item=display');
  const setting = name => page.getByRole('switch', { name, exact: true });
  const body = page.locator('[data-chat-role=assistant]');
  const group = body.locator('.anx-tool-group');
  const receipts = group.locator('.anx-step');
  const popup = page.getByRole('group', { name: '整条回答的用量' });
  const info = button('整条回答用量');
  const viewport = page.locator('[data-chat-scroll=global]');
  const safe = async () => {
    assert(await viewport.evaluate(el => el.scrollWidth <= el.clientWidth + 1), 'horizontal transcript overflow');
    assert(await page.evaluate(() => document.documentElement.scrollWidth <= innerWidth));
  };
  if (!touch) await page.setViewportSize({ width: 1240, height: 1010 });
  await go();
  await page.waitForFunction(() => {
    const code = document.querySelector('.anx-chat-code pre code');
    const words = CSS.highlights?.get('anx-code-keyword');
    return code && (words ? [...words].some(r => code.contains(r.startContainer) &&
      r.startContainer.nodeValue.slice(r.startOffset, r.endOffset) === 'const') : code.querySelector('.hljs-keyword'));
  });
  await viewport.evaluate(el => { el.scrollTop = 0; });
  assert.equal(await body.locator('img').count(), 0);
  assert.match(await body.innerText(), /首字 2.88 秒[\s\S]*用时 264.5 秒/);
  assert.doesNotMatch(await body.textContent(), /本轮上下文|缓存命中|已完成的工具步骤|首次请求/);
  assert.equal(await page.locator('[data-chat-role=user] strong').innerText(), '长篇翻译手册');
  assert.equal(await group.evaluate(node => node.open), true);
  assert.equal(await receipts.count(), 4);
  assert.equal(await receipts.first().evaluate(node => node.open), false);
  await activate(receipts.first().locator('summary'));
  await receipts.first().getByText('统一译名', { exact: true }).waitFor();
  await activate(receipts.first().locator('summary'));
  await safe();
  const file = body.locator('.anx-file-preview');
  assert(await file.evaluate(el => el.scrollHeight > el.clientHeight &&
    el.clientHeight <= parseFloat(getComputedStyle(el).fontSize) * 8 + 1));
  await snap(ui + '-reply-default');
  await activate(button('展开文件预览'));
  assert.equal(await file.getAttribute('data-expanded'), 'true');
  assert(await file.evaluate(el => el.scrollHeight <= el.clientHeight + 1));
  await activate(button('缩小预览'));
  await activate(button('长篇翻译项目手册.md'));
  assert(await body.locator('.anx-file-preview').isHidden());
  await activate(button('长篇翻译项目手册.md'));
  await activate(button('折叠代码块'));
  assert(await body.locator('.anx-chat-code pre').isHidden());
  await page.evaluate(() => Object.defineProperty(navigator, 'clipboard', {
    configurable: true, value: { writeText: async text => { window.copiedReply = text; } },
  }));
  await activate(button('复制代码'));
  assert.equal(await page.evaluate(() => window.copiedReply), lines.slice(13, 15).join('\n'));
  await activate(button('展开代码块'));
  await activate(button('复制回答'));
  assert.equal(await page.evaluate(() => window.copiedReply), answer.content);
  await activate(body.getByRole('button', { name: /^引用预览/ }));
  assert.equal(await body.locator('.anx-reply-citation strong').innerText(), '统一译名');
  await safe();
  // Reach the answer controls before hovering. Returning to the tail removes
  // the jump button and gives its row back to the transcript.
  const latest = button('回到最新消息');
  if (await latest.isVisible()) {
    await activate(latest);
    await latest.waitFor({ state: 'hidden' });
  }
  await info.scrollIntoViewIfNeeded();
  await (await info.elementHandle()).waitForElementState('stable');
  if (!touch) {
    await info.hover();
    await popup.waitFor();
    await page.mouse.move(1, 1);
    await popup.waitFor({ state: 'hidden' });
  }
  await activate(info);
  await popup.waitFor();
  assert.deepEqual(await popup.locator('div').allTextContents(), [
    'input_tokens:741,057', 'output_tokens:1,098', 'total_tokens:742,155',
    'cached_tokens:643,798', 'reasoning_tokens:36',
  ]);
  assert(await popup.evaluate(el => {
    const r = el.getBoundingClientRect();
    return r.x >= 0 && r.y >= 0 && r.right <= innerWidth && r.bottom <= innerHeight;
  }));
  await snap(ui + '-reply-usage');
  await page.keyboard.press('Escape');
  await popup.waitFor({ state: 'hidden' });
  await activate(info);
  await activate(body.locator('.anx-reply-name'));
  await popup.waitFor({ state: 'hidden' });
  await activate(page.locator('summary[aria-label="会话菜单"]'));
  await activate(page.getByRole('link', { name: 'AI 会话设置', exact: true }));
  await page.getByRole('dialog', { name: '对话所需设置' }).waitFor();
  await setting('默认折叠代码块').waitFor();
  assert.equal(await page.getByRole('switch').count(), 8);
  await activate(setting('在用户消息中渲染 Markdown'));
  await activate(setting('在文件和引用预览中渲染 Markdown'));
  await activate(setting('折叠中间步骤'));
  await activate(setting('始终展开详细信息'));
  await activate(setting('默认折叠代码块'));
  await activate(setting('长行自动换行'));
  await activate(setting('代码语法高亮'));
  const font = page.getByLabel('会话字号', { exact: true });
  await font.press('End');
  assert.equal(await font.inputValue(), '24');
  await flush();
  await snap(ui + '-reply-settings');
  await activate(button('返回对话'));
  await group.waitFor();
  assert.equal(await group.evaluate(el => el.open), false);
  assert.equal(await body.locator('.anx-chat-code pre').isHidden(), true);
  assert(page.url().endsWith('/ai?session=a1'));
  await page.setViewportSize({ width: 320, height: 690 });
  await page.reload();
  await group.waitFor();
  await safe();
  assert.equal(await group.evaluate(el => el.open), false);
  assert.match(await group.innerText(), /已完成 4 个步骤/);
  await activate(group.locator(':scope > summary'));
  assert.equal(await receipts.first().evaluate(el => el.open), true);
  assert.match(await receipts.first().innerText(), /\*\*统一译名\*\*/);
  assert.match(await body.locator('.anx-file-preview').innerText(), /# 长篇翻译项目手册/);
  assert.equal(await page.locator('[data-chat-role=user] strong').count(), 0);
  assert.equal(await body.locator('[data-chat-answer] > .anx-reading-markdown strong').innerText(), '统一译名');
  const findFolded = async (term, target) => {
    assert(await target.isHidden());
    await activate(page.locator('.anx-turn-nav > summary'));
    const search = page.getByLabel('输入轮次或关键词');
    await search.fill(term);
    await activate(page.locator('.anx-turn-matches mark').filter({ hasText: term }));
    await target.waitFor();
    assert(await page.evaluate(text => {
      const match = CSS.highlights?.get('anx-turn-hit');
      const hit = match && [...match][0];
      const rect = hit?.getBoundingClientRect();
      const bounds = document.querySelector('[data-chat-scroll]').getBoundingClientRect();
      return hit?.toString() === text && rect.height && rect.top >= bounds.top && rect.bottom <= bounds.bottom;
    }, term), 'a folded turn search hit must become visible in the transcript');
    await activate(button('返回第 1 轮'));
    await target.waitFor({ state: 'hidden' });
  };
  await activate(button('长篇翻译项目手册.md'));
  await findFolded('未决问题清单', body.locator('.anx-file-preview'));
  await findFolded('Werktitel', body.locator('.anx-chat-code pre'));
  await activate(button('展开代码块'));
  const code = body.locator('.anx-chat-code pre');
  assert.equal(await code.evaluate(el => getComputedStyle(el).whiteSpace), 'pre');
  assert(await code.evaluate(el => !el.querySelector('.hljs-keyword') &&
    ![...CSS.highlights?.keys() ?? []].some(key => key.startsWith('anx-code-'))));
  assert.equal(await body.locator('[data-chat-answer]').evaluate(el => getComputedStyle(el).fontSize), '24px');
  await safe();
  await snap(ui + '-reply-narrow');
  await settings();
  await activate(setting('在回答消息中渲染 Markdown'));
  assert(await setting('代码语法高亮').isDisabled());
  await activate(setting('在文件和引用预览中渲染 Markdown'));
  assert(await setting('代码语法高亮').isEnabled());
  await flush();
  await go();
  await body.locator('.anx-file-preview strong').waitFor();
  assert.match(await body.locator('[data-chat-answer] > .anx-chat-raw').innerText(), /\*\*统一译名\*\*/);
  assert.equal(await body.locator('.anx-chat-code').count(), 0);
  await safe();
  console.log('PASS', ui, 'five reply counters, timing, tools, code and file preview, folded turn search, independent Markdown and cloud settings');
}

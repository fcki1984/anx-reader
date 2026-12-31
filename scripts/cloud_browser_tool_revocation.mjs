// CHECK_TOOL_REVOKE=1 CHECK_READING_TOOLS=1 node scripts/cloud_browser_assistance.mjs
import assert from 'node:assert/strict';

export async function checkRevocation({ page, bound, ai, send, read, calls, wait, snap, freshReader }) {
  const peer = await page.context().newPage();
  try {
    await peer.goto(page.url());
    await peer.getByTestId('ai-chat-input').waitFor();
    await peer.locator('summary[aria-label^="工具"]').first().click();
    for (const window of [page, peer]) await window.getByText('书架与阅读历史', { exact: true }).click();
    const shelf = (window) => window.getByLabel('查看书架', { exact: true });
    for (let i = 0; i < 2; i++) {
      await shelf(page).check();
      await wait(() => shelf(peer).isChecked());
      await shelf(peer).uncheck();
      await wait(async () => !(await shelf(page).isChecked()));
      assert(await page.getByLabel('允许按需调用阅读技能').isChecked());
    }
    console.log('PASS peer revokes a saved grant twice, preserving unrelated saved permissions');
    await peer
      .getByRole('navigation', { name: '主导航' })
      .getByRole('link', { name: '设置', exact: true })
      .click();
    await peer.getByRole('button', { name: 'AI 设置', exact: true }).click();
    await peer.getByRole('button', { name: '工具默认权限', exact: true }).click();
    await page.locator('summary[aria-label="联网搜索"]').click();
    const web = page.getByLabel(/允许联网搜索/);
    await web.check();
    assert.equal(await page.locator('.anx-web-picker select').count(), 0);
    const sent = [];
    page.on('request', (r) => {
      if (r.url().endsWith('/api/ai/chat/stream')) sent.push(r.postDataJSON());
    });
    const count = calls.length;
    let entered, finish;
    const saving = new Promise((resolve) => {
      entered = resolve;
    });
    const hold = new Promise((resolve) => {
      finish = resolve;
    });
    const intercept = async (route) => {
      if (route.request().method() === 'GET') {
        entered();
        await hold;
      }
      await route.continue();
    };
    const path = '**/api/services/config';
    await page.route(path, intercept);
    const question = '核对模型时撤回联网许可';
    try {
      await ai.fill(question);
      await page.getByTestId('ai-chat-send-btn').click();
      await Promise.race([
        saving,
        page.waitForTimeout(10000).then(() => {
          throw Error('missing preflight');
        }),
      ]);
      await peer.getByLabel('联网搜索默认权限').selectOption('off');
      await wait(async () => (await web.isDisabled()) && !(await web.isChecked()));
    } finally {
      finish();
    }
    await page.getByText(/权限已变化，本次未请求模型/).waitFor();
    await page.unroute(path, intercept);
    const saved = (await read('ai/sessions')).sessions.find((s) => s.id === bound.id);
    assert.notEqual(saved.messages.at(-1).content, question);
    assert.equal(await ai.inputValue(), question);
    assert.equal(sent.length, 0);
    assert.equal(calls.length, count);
    await page.getByText(/权限已变化，本次未请求模型/).scrollIntoViewIfNeeded();
    await snap('revoked-before-dispatch');
    await peer.getByLabel('联网搜索默认权限').selectOption('ask');
    await wait(async () => !(await web.isDisabled()) && await web.isChecked());
    const menu = page.locator('summary[aria-label="联网搜索"]');
    if (!await web.isVisible()) await menu.click();
    await web.uncheck();
    await menu.click();
    assert(!(await web.isChecked()));
    await send('rechecked', '使用现在的权限继续');
    assert.equal(sent.length, 1);
    assert.equal(sent[0].webSearch, undefined);
    assert.equal(sent[0].webAgent, undefined);
    assert.equal(sent[0].useSkills, true);
    console.log(
      'PASS draft survives peer denial during preflight, no model request or fallback, later send excludes web',
    );
    await menu.click();
    await web.check();
    await page.evaluate(async () => (await import('/src/api/cloudState.ts')).cloudState.flush());
  } finally {
    await peer.close();
  }
  await page.context().close();
  const reopen = async () => {
    const screen = await freshReader();
    await screen.getByRole('navigation', { name: '主导航' })
      .getByRole('link', { name: 'AI 对话', exact: true }).click();
    await screen.waitForURL((u) => u.searchParams.get('session') === bound.id);
    await screen.getByTestId('ai-chat-input').waitFor();
    await screen.locator('summary[aria-label="联网搜索"]').click();
    return screen;
  };
  const clean = await reopen();
  const selected = clean.getByLabel(/允许联网搜索/);
  assert(await selected.isChecked());
  assert.equal(await clean.locator('.anx-web-picker select').count(), 0);
  await clean.locator('summary[aria-label="联网搜索"]').click();
  assert(await clean.getByLabel('允许按需调用阅读技能').isChecked());
  assert(await clean.getByLabel('计算器', { exact: true }).isChecked());
  assert(await clean.getByLabel('当前时间', { exact: true }).isDisabled());
  assert(!(await clean.getByLabel('查看书架', { exact: true }).isChecked()));
  const request = clean.waitForRequest((r) => r.url().endsWith('/api/ai/chat/stream'));
  await clean.getByTestId('ai-chat-input').fill('换浏览器继续原会话');
  await clean.getByTestId('ai-chat-send-btn').click();
  const body = (await request).postDataJSON();
  assert.equal(body.sessionId, bound.id);
  assert.equal(body.webAgent, undefined);
  assert.equal(body.webTarget, undefined);
  assert.equal(body.webDefault, undefined);
  assert.match(body.webSearch, /^http:\/\/127\.0\.0\.1:\d+\/v1\/search$/);
  assert.equal(body.useSkills, true);
  assert(!body.otherBooks && !body.discussionGrant && !body.replyGrant);
  await wait(async () => (await read('ai/sessions')).sessions.find((s) => s.id === bound.id)?.messages
    .at(-1)?.role === 'assistant');
  await clean.locator('summary[aria-label="联网搜索"]').click();
  await selected.uncheck();
  await clean.evaluate(async () => (await import('/src/api/cloudState.ts')).cloudState.flush());
  await clean.close();
  const again = await reopen();
  assert(!(await again.getByLabel(/允许联网搜索/).isChecked()));
  await again.getByText('已单独设置本对话 · 云库默认关闭').waitFor();
  await again.close();
  console.log('PASS two clean logins resume the session, apply tool defaults, send with direct web search, then restore the explicit web-off choice');

}

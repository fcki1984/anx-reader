// CHECK_TOOL_REVOKE=1 CHECK_READING_TOOLS=1 node scripts/cloud_browser_assistance.mjs
import assert from 'node:assert/strict';

export async function checkRevocation({ page, bound, ai, send, read, calls, wait, snap }) {
  const peer = await page.context().newPage();
  try {
    await peer.goto(page.url());
    await peer.getByTestId('ai-chat-input').waitFor();
    await peer.locator('header details summary').first().click();
    for (const window of [page, peer]) await window.getByText('允许读取', { exact: true }).click();
    const shelf = (window) => window.getByLabel('书架和分组', { exact: true });
    for (let i = 0; i < 2; i++) {
      // The second revocation saves the same 'off' value again.
      await shelf(page).check();
      await shelf(peer).check();
      await shelf(peer).uncheck();
      await wait(async () => !(await shelf(page).isChecked()));
      assert(await page.getByLabel('允许按需调用阅读技能').isChecked());
    }
    console.log('PASS peer revokes a temporary grant twice, preserving unrelated saved permissions');
    await peer
      .getByRole('navigation', { name: '主导航' })
      .getByRole('link', { name: '设置', exact: true })
      .click();
    await peer.getByRole('button', { name: 'AI', exact: true }).click();
    await peer.getByText('本浏览器的工具与技能权限', { exact: true }).click();
    await peer
      .locator('summary')
      .filter({ hasText: /^检索、技能与视图 ·/ })
      .click();
    const web = page.getByRole('checkbox', { name: /允许联网搜索/ });
    await web.check();
    await page.getByLabel('联网搜索子代理', { exact: true }).selectOption({ index: 1 });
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
      if (route.request().method() === 'PUT') {
        entered();
        await hold;
      }
      await route.continue();
    };
    const path = '**/api/ai/sessions/' + encodeURIComponent(bound.id);
    await page.route(path, intercept);
    const question = '保存过程中撤回联网许可';
    try {
      await ai.fill(question);
      await page.getByTestId('ai-chat-send-btn').click();
      await Promise.race([
        saving,
        page.waitForTimeout(10000).then(() => {
          throw Error('missing saved turn');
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
    assert.equal(saved.messages.at(-1).content, question);
    assert.equal(sent.length, 0);
    assert.equal(calls.length, count);
    await page.getByText(/权限已变化，本次未请求模型/).scrollIntoViewIfNeeded();
    await snap('revoked-before-dispatch');
    await peer.getByLabel('联网搜索默认权限').selectOption('ask');
    await wait(async () => !(await web.isDisabled()));
    assert(!(await web.isChecked()));
    await send('rechecked', '使用现在的权限继续');
    assert.equal(sent.length, 1);
    assert.equal(sent[0].webSearch, undefined);
    assert.equal(sent[0].webAgent, undefined);
    assert.equal(sent[0].useSkills, true);
    console.log(
      'PASS saved question survives peer denial during PUT, no model request or fallback, later send excludes web',
    );
  } finally {
    await peer.close();
  }
}

// CHECK_SCENE_PERMISSIONS=1 node scripts/cloud_browser_assistance.mjs
import assert from 'node:assert/strict';
import { once } from 'node:events';
import http from 'node:http';

export async function checkScenePermissions({
  page,
  tab,
  button,
  read,
  api,
  headers,
  wait,
  snap,
  width,
  url,
  freshReader,
}) {
  const calls = [];
  let hold = false;
  const mock = http.createServer(async (req, res) => {
    const chunks = [];
    for await (const chunk of req) chunks.push(chunk);
    const body = JSON.parse(Buffer.concat(chunks).toString());
    calls.push(body.model);
    res.writeHead(200, { 'content-type': 'text/event-stream; charset=utf-8' });
    if (hold) {
      res.write('data: {"choices":[{"delta":{"content":"等待撤回许可"}}]}\n\n');
      return;
    }
    res.end('data: {"choices":[{"delta":{"content":"已接收这次提问。"}}]}\n\ndata: [DONE]\n\n');
  });
  mock.listen(0, '127.0.0.1');
  await once(mock, 'listening');
  const settings = await freshReader();
  const errors = [];
  settings.on('pageerror', (err) => errors.push(err.message));
  const writes = [];
  for (const screen of [page, settings]) {
    screen.on('request', (req) => {
      const { pathname, protocol, origin } = new URL(req.url());
      if (protocol.startsWith('http') && origin !== new URL(url).origin) errors.push('external');
      if (pathname.startsWith('/api/') && req.method() !== 'GET') writes.push(pathname);
    });
  }
  try {
    const baseUrl = 'http://127.0.0.1:' + mock.address().port + '/v1';
    await api(
      'PUT',
      'services/config',
      {
        ai: {
          activeProviderId: 'test',
          providers: [
            {
              id: 'test',
              name: '本地模拟',
              model: 'reader',
              models: ['reader', 'alternate'],
              protocol: 'openai',
              baseUrl,
            },
          ],
        },
      },
      headers,
    );
    const before = await read('services/config');
    await tab('设置');
    await button('AI 设置').click();
    await button('会话标题与标签').click();
    const names = ['对话', '想法中的 @AI', 'AI 翻译与解释', 'AI 文字识别与校对', '会话标题与标签生成'];
    const control = (name, screen = settings) => screen.getByRole('checkbox', { name, exact: true });
    const title = page.getByLabel(/首次回复后生成标题和标签/);
    assert.equal(await title.isChecked(), false);
    await title.check();
    await button('按场景指定模型').click();
    for (const name of names) await control(name, page).uncheck();
    await button('返回会话标题与标签').click();
    assert(await title.isDisabled());
    await button('按场景指定模型').click();
    await page.evaluate(async () => (await import('/src/api/cloudState.ts')).cloudState.flush());
    await page.reload();
    for (const name of names) assert.equal(await control(name, page).isChecked(), false);
    await control('对话', page).scrollIntoViewIfNeeded();
    await snap('per-library-scenes');
    await settings.goto(page.url());
    for (const name of names) assert.equal(await control(name).isChecked(), false);
    assert.deepEqual(await read('services/config'), before);
    assert(!writes.includes('/api/services/config'));
    console.log(
      'PASS five cloud switches persist across reload and an independent login, automatic titles pause, no service config writes',
    );
    await width(1240);
    await tab('AI 对话');
    const input = page.getByTestId('ai-chat-input');
    const send = page.getByTestId('ai-chat-send-btn');
    const picker = page.getByTestId('chat-model-select');
    await input.fill('本轮应仅保存提问');
    assert(await send.isDisabled());
    assert(await picker.isDisabled());
    await control('对话').check();
    await wait(() => send.isEnabled());
    await picker.selectOption(JSON.stringify(['test', 'alternate']));
    let revoked = false;
    await page.route('**/api/ai/sessions/*', async (route) => {
      if (route.request().method() === 'PUT' && !revoked) {
        await control('对话').uncheck();
        await wait(() => page.evaluate(async () => !(await import('/src/api/scenePermissions.ts')).sceneEnabled('chat')));
        revoked = true;
      }
      await route.continue();
    });
    await send.click();
    await wait(async () => revoked && (await picker.isDisabled()) && !(await input.inputValue()));
    await wait(
      async () => (await read('ai/sessions')).sessions[0]?.messages[0]?.content === '本轮应仅保存提问',
    );
    const details = button('标题与标签');
    const menu = page.locator('summary[aria-label="会话菜单"]');
    await menu.click();
    await details.waitFor();
    await menu.click();
    await send.waitFor();
    assert.equal(calls.length, 0);
    assert(!writes.includes('/api/ai/chat/stream'));
    console.log(
      'PASS another tab revokes chat during save, manual override cannot send, saved question retained',
    );
    await control('对话').check();
    await wait(() => picker.isEnabled());
    await page.getByTestId('ai-new-session-btn').click();
    // The fixed composer remains mounted while React Router changes the
    // draft slot. Wait for the new conversation before interacting with it.
    await details.waitFor({ state: 'hidden' });
    await page.waitForURL((u) => !u.searchParams.has('session'));
    await picker.selectOption(JSON.stringify(['test', 'alternate']));
    await input.fill('恢复后再发送');
    await send.click();
    await page.getByText('已接收这次提问。', { exact: true }).last().waitFor();
    await wait(async () => (await input.isEnabled()) && !(await input.inputValue()));
    await menu.click();
    await details.click();
    const editor = page.getByRole('dialog', { name: '标题与标签' });
    await editor.getByText(/当前云库已关闭会话标题/).waitFor();
    assert(await editor.getByLabel('对话标题').isEnabled());
    assert.equal(await editor.getByRole('button', { name: /重新生成/ }).count(), 0);
    await control('会话标题与标签生成').check();
    await editor.getByRole('button', { name: /重新生成/ }).waitFor();
    assert.deepEqual(calls, ['alternate']);
    assert(!writes.includes('/api/ai/turn-assistance'));
    assert(!writes.includes('/api/ai/maintenance/title'));
    assert.deepEqual(await read('services/config'), before);
    assert.deepEqual(errors, []);
    console.log(
      'PASS explicit send reaches the selected loopback model once, no automatic or manual title call on re-enable',
    );
    await editor.getByRole('button', { name: '取消', exact: true }).click();
    hold = true;
    await input.fill('生成过程中关闭');
    await send.click();
    await wait(async () => calls.length === 2 && (await button('停止').isEnabled()));
    await control('对话').uncheck();
    await wait(() => writes.includes('/api/ai/chat/stop'));
    await send.waitFor();
    assert(await send.isDisabled());
    assert.equal(writes.filter((path) => path === '/api/ai/chat/stop').length, 1);
    assert.equal(calls.length, 2);
    assert.deepEqual(errors, []);
    console.log(
      'PASS another browser closes the active scene, exactly one request-specific stop, no more model calls',
    );
  } finally {
    await settings.close();
    mock.closeAllConnections();
    mock.close();
  }
}

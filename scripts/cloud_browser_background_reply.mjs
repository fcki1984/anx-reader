// CHECK_BACKGROUND=1 node scripts/cloud_browser_chat_drafts.mjs
// All requests, including the SSE stream, stay inside the synthetic fixture.
import assert from 'node:assert/strict';
import { revealReaderToolbar } from './cloud_browser_reader_tools.mjs';

export async function checkBackgroundReply({ page, url, sessions, notifySession }) {
  await page.setViewportSize({ width: 1240, height: 800 });
  let turn;
  const reads = [], stops = [], posts = [], lookups = [];
  const session = sessions[0];
  await page.route('**/api/ai/turns**', async route => {
    const req = route.request();
    const u = new URL(req.url());
    if (u.pathname.endsWith('/read')) {
      const body = req.postDataJSON();
      reads.push(body);
      if (turn.submissionId === body.submissionId && turn.seq === body.seq) turn.unread = false;
      return route.fulfill({ json: { ok: true } });
    }
    const query = u.searchParams;
    if (query.has('submissionId')) lookups.push(query.get('submissionId'));
    const matches = turn && (query.size ? [...query].every(([k, v]) => turn[k] === v)
      : turn.unread || turn.status === 'running');
    return route.fulfill({ json: { turns: matches ? [turn] : [] } });
  });
  await page.route('**/api/ai/chat/stop', async route => {
    stops.push(route.request().postDataJSON().requestId);
    return route.fulfill({ json: { ok: true } });
  });
  await page.route('**/api/ai/chat/stream', async route => {
    const body = route.request().postDataJSON();
    posts.push(body);
    assert.equal(body.sessionWrite.revision, session.revision);
    session.messages = body.sessionWrite.messages;
    session.revision++;
    session.replying = true;
    turn = {
      sessionId: session.id, bookKey: session.bookKey, questionId: session.messages.at(-1).id,
      submissionId: body.submissionId, requestId: 'original', status: 'running', canStop: true,
      seq: 2, revision: session.revision, text: '已生成第一段', unread: false, updatedAtMs: 1,
      toolSteps: [{ status: 'pending', name: 'search_web' }],
    };
    return route.fulfill({ json: { ...turn, session } });
  });
  await page.goto(url + '/ai?session=' + session.id);
  await page.getByText('回答a1', { exact: true }).waitFor();
  await page.evaluate(() => {
    const fetch = window.fetch;
    window.fetch = async (resource, options) => {
      const result = await fetch(resource, options);
      if (!String(resource).endsWith('/api/ai/chat/stream')) return result;
      const receipt = await result.json();
      return new Response(new ReadableStream({
        start(controller) {
          const emit = (event, data) => controller.enqueue(new TextEncoder().encode(
            'event: ' + event + '\ndata: ' + JSON.stringify(data) + '\n\n'));
          emit('started', receipt);
          emit('delta', { text: receipt.text });
          window.failTurn = () => {
            emit('error', { message: '服务暂时限流。' });
            controller.close();
          };
        },
      }));
    };
  });
  await page.getByTestId('ai-chat-input').fill('请核对今天的消息');
  await page.getByTestId('ai-chat-send-btn').click();
  await page.getByText('已生成第一段', { exact: true }).waitFor();
  await page.getByText('会话a2', { exact: true }).click();
  await page.getByText('正在后台回答', { exact: true }).waitFor();
  await page.getByText('回答a2', { exact: true }).waitFor();
  assert.equal(stops.length, 0);
  assert.equal(reads.length, 0);
  turn.text += '，随后查网页';
  await page.getByRole('button', { name: '查看', exact: true }).click();
  await page.getByText(turn.text, { exact: true }).waitFor();
  assert(lookups.includes(turn.submissionId));
  await page.getByText('正在查网页…', { exact: true }).waitFor();
  await page.getByText('会话a2', { exact: true }).click();
  await page.getByText('回答a2', { exact: true }).waitFor();
  Object.assign(turn, {
    status: 'failed', canStop: false, seq: 3, unread: true, text: '', canRetryReadOnly: true,
    error: { stage: 'search', code: 'search_429', message: '服务暂时限流。', traceId: 'trace-1' },
    toolSteps: [{ status: 'failed', name: 'search_web', code: 'search_429', message: '服务暂时限流。' }],
  });
  session.replying = false;
  await page.evaluate(() => window.failTurn());
  await notifySession();
  await page.locator('nav [aria-label="回答失败"]').waitFor();
  await page.getByText('回答a2', { exact: true }).waitFor();
  assert.equal(reads.length, 0);
  const unread = page.locator('[data-chat-session="a1"]');
  await unread.locator('.anx-unread-dot').waitFor();
  assert.equal((await unread.locator('.anx-history-row').innerText()).trim(), '会话a1');
  await unread.getByRole('button', { name: '管理会话 会话a1' }).click();
  const menu = page.getByRole('dialog', { name: '更多操作' });
  await menu.getByRole('button', { name: '复制与导出' }).click();
  await page.getByRole('dialog', { name: '复制与导出' }).getByRole('button', { name: '导出 Markdown' }).waitFor();
  await page.keyboard.press('Escape');
  await menu.getByRole('button', { name: '删除', exact: true }).waitFor();
  await page.keyboard.press('Escape');
  await menu.waitFor({ state: 'hidden' });
  await unread.locator('.anx-unread-dot').waitFor();
  assert(new URL(page.url()).searchParams.get('session') === 'a2');
  assert.equal(reads.length, 0);
  console.log('PASS title and unread dot only, More and export do not switch conversations or acknowledge replies');
  await page.goto(url + '/read/a');
  await revealReaderToolbar(page);
  await page.getByTestId('epub-ai-btn').locator('[aria-label="回答失败"]').waitFor();
  await page.getByTestId('epub-ai-btn').click();
  await page.waitForFunction(() => document.querySelector('[aria-label="本书对话"]')?.disabled === false);
  const picker = page.getByLabel('本书对话', { exact: true });
  assert.equal(await picker.inputValue(), '');
  assert.equal(reads.length, 0);
  const question = page.locator('[data-chat-row="' + turn.questionId + '"]');
  assert.equal(await question.count(), 0);
  await page.getByRole('button', { name: '管理本书会话' }).click();
  await openBackground(page, '回答失败');
  await page.getByRole('dialog', { name: '管理本书对话' }).waitFor({ state: 'detached' });
  assert.equal(await picker.inputValue(), session.id);
  await question.getByRole('button', { name: '重新搜索' }).waitFor();
  await question.getByRole('button', { name: '重新回答' }).waitFor();
  await question.getByText(/回答失败.*搜索服务/).click();
  await question.getByText(/排查编号 trace-1/).waitFor();
  await page.getByTestId('epub-ai-btn').locator('[aria-label="回答失败"]').waitFor({ state: 'detached' });
  assert.equal(new URL(page.url()).pathname, '/read/a');
  assert.deepEqual(reads, [{ submissionId: turn.submissionId, seq: 3 }]);
  assert.equal(posts.length, 1);
  assert.equal(stops.length, 0);
  console.log('PASS single POST, switch session, background notice, live snapshot, failed badge, exact reader question and read acknowledgement');
}

// The badge only signals activity. Only the entry in the list opens a particular answer.
async function openBackground(page, status) {
  const button = page.getByRole('button', { name: /^后台回复/ });
  if (!await button.isVisible() && !await page.getByRole('dialog', { name: '管理本书对话' }).isVisible()) {
    await page.getByRole('button', { name: '会话列表', exact: true }).click();
  }
  await button.click();
  await page.getByRole('group', { name: '后台回复' }).getByRole('button').filter({ hasText: status }).click();
}

// CHECK_BACKGROUND_HUB=1 node scripts/cloud_browser_assistance.mjs
// The app, cloud hub and upstream stream all use temporary loopback ports.
export async function checkThoughtHub({ page, read, api, headers, address, wait, snap, url, freshReader }) {
  const { createServer } = await import('node:http');
  const { once } = await import('node:events');
  const posts = [], stops = [], calls = [];
  const first = '这次只生成到这里';
  const next = '同一问题的新回复';
  const chat = '这是另一条后台回答';
  const branch = '这次是完整的新回答';
  let finishChat, failRetry;
  const upstream = createServer(async (req, res) => {
    const chunks = [];
    for await (const chunk of req) chunks.push(chunk);
    calls.push(JSON.parse(Buffer.concat(chunks).toString()));
    if (calls.length === 4) {
      failRetry = () => {
        res.writeHead(401, { 'content-type': 'application/json' });
        res.end(JSON.stringify({ error: { message: 'private upstream message' } }));
      };
      return;
    }
    res.writeHead(200, { 'content-type': 'text/event-stream; charset=utf-8' });
    const text = calls.length === 1 ? first : calls.length === 2 ? next : calls.length === 5 ? branch : chat;
    res.write('data: ' + JSON.stringify({ choices: [{ delta: { content: text } }] }) + '\n\n');
    if (calls.length === 2 || calls.length === 5) res.end('data: [DONE]\n\n');
    if (calls.length === 3) finishChat = () => res.end('data: [DONE]\n\n');
  });
  upstream.listen(0, '127.0.0.1');
  await once(upstream, 'listening');
  let peer, sibling;
  const observe = async screen => {
    await screen.addInitScript(() => {
      window.turnEvents = [];
      window.EventSource = class extends window.EventSource {
        constructor(...args) {
          super(...args);
          this.addEventListener('ready', () => { window.observing = true; });
          this.addEventListener('ai-turns', event => window.turnEvents.push(event.data));
        }
      };
    });
    await screen.goto(url + 'settings');
    await screen.waitForFunction(() => window.observing);
    await screen.getByRole('navigation', { name: '主导航' }).waitFor();
  };
  try {
    await api('PUT', 'services/config', {
      ai: { activeProviderId: 'local', providers: [{
        id: 'local', name: '本地模拟', model: 'reader', protocol: 'openai',
        baseUrl: 'http://127.0.0.1:' + upstream.address().port + '/v1',
      }] },
    }, headers);
    const imported = await fetch(address + '/api/books/import', {
      method: 'POST', headers: { ...headers, 'x-filename': 'discussion.txt' },
      body: '第一章 灯光\n窗前的灯光明亮。',
    });
    assert.equal(imported.status, 201);
    const book = (await imported.json()).bookKey;
    const notes = 'books/' + encodeURIComponent(book) + '/notes';
    const original = await api('POST', notes, {
      type: 'thought', cfi: 'anchor', chapter: '第一章', content: '窗前的灯光明亮。', readerNote: '第一楼',
    }, headers);
    const link = (thought) => url + 'notes?' + new URLSearchParams({ book, thought });
    page.on('request', req => {
      if (req.url().endsWith('/api/ai/chat/stream')) posts.push(req.postDataJSON());
      if (req.url().endsWith('/api/ai/chat/stop')) stops.push(req.postDataJSON().requestId);
    });
    await page.goto(link(original.thoughtId));
    const thread = page.getByRole('dialog', { name: '这段的讨论' });
    sibling = await page.context().newPage();
    await sibling.goto(link(original.thoughtId));
    await sibling.getByTestId('thought-input').waitFor();
    await thread.getByTestId('thought-input').fill('@AI 讨论灯光');
    await thread.getByRole('button', { name: '发送想法' }).click();
    await thread.locator('[data-live-reply]').getByText(first, { exact: true }).waitFor();
    await sibling.locator('[data-live-reply]').getByText(first, { exact: true }).waitFor({ timeout: 8000 });
    await sibling.close();
    sibling = undefined;
    console.log('PASS sibling with an open discussion loads a new question and its preview without a notes sync echo');
    assert.equal(posts.length, 1);
    const posted = posts[0];
    const question = posted.thoughtWrite.clientThoughtId;
    const lookup = async () => (await read('ai/turns?submissionId=' + posted.submissionId)).turns[0];
    const task = await lookup();
    assert.equal(task.thoughtId, question);
    assert.equal(task.status, 'running');
    await thread.getByRole('button', { name: '关闭想法面板' }).click();
    await page.getByText('正在后台回答', { exact: true }).waitFor();
    await page.getByRole('button', { name: '查看', exact: true }).click();
    await page.waitForURL(loc => loc.searchParams.get('thought') === question);
    await thread.locator('[data-live-reply]').getByText(first, { exact: true }).waitFor();
    await page.reload();
    await thread.locator('[data-live-reply]').getByText(first, { exact: true }).waitFor();
    peer = await freshReader();
    await peer.goto(link(question));
    await peer.locator('[data-live-reply]').getByText(first, { exact: true }).waitFor();
    assert.equal(await peer.getByRole('button', { name: '停止生成' }).count(), 0);
    await peer.close();
    peer = undefined;
    assert.equal(calls.length, 1);
    assert.deepEqual(stops, []);
    await thread.getByRole('button', { name: '停止生成' }).click();
    await thread.getByText('已停止生成', { exact: true }).waitFor();
    assert.deepEqual(stops, [task.requestId]);
    assert.equal((await lookup()).status, 'stopped');
    await snap('stopped-thought');
    console.log('PASS one @AI submission, close, notice, exact floor, reload, another device observes, owner stops and retains text');
    page.once('dialog', dialog => dialog.accept());
    await thread.getByRole('button', { name: '重新回答', exact: true }).click();
    await thread.getByText(next, { exact: true }).waitFor();
    await wait(async () => (await read(notes)).notes.filter(n => n.isAiThought).length === 2);
    await page.reload();
    await thread.getByText(next, { exact: true }).waitFor();
    await thread.getByText(first, { exact: true }).waitFor();
    const saved = (await read(notes)).notes;
    assert.equal(posts.length, 2);
    assert.equal(calls.length, 2);
    assert.equal(posts[1].thoughtWrite, undefined);
    assert.equal(posts[1].thought.operationId, posted.thought.operationId);
    assert.notEqual(posts[1].submissionId, posted.submissionId);
    assert.equal(saved.filter(n => n.readerNote === '@AI 讨论灯光').length, 1);
    assert.equal(saved.filter(n => n.isAiThought && n.replyTo === question).length, 2);
    assert.equal(saved.find(n => n.readerNote === first).interruption, 'stopped');
    assert.equal(await thread.getByRole('button', { name: '重新回答' }).count(), 0);
    await thread.getByText(next, { exact: true }).scrollIntoViewIfNeeded();
    await snap('recovered-thought');
    console.log('PASS explicit retry keeps the original question and both replies after reload, without another automatic send');

    peer = await freshReader();
    sibling = await page.context().newPage();
    const observers = [sibling, peer];
    await Promise.all(observers.map(observe));
    const badge = async (label, state = 'visible') => Promise.all(observers.map(screen =>
      screen.locator('nav [aria-label="' + label + '"]').waitFor({ state, timeout: 8000 })));
    const notifications = async expected => {
      for (const screen of observers) {
        await screen.waitForFunction(n => window.turnEvents.length >= n, expected.length, { timeout: 8000 });
        assert.deepEqual(await screen.evaluate(() => window.turnEvents.splice(0)), expected);
      }
    };
    await page.goto(url + 'ai');
    await page.getByTestId('ai-chat-input').fill('请保留这轮后台回答');
    let enter, resume;
    const checking = new Promise(resolve => { enter = resolve; });
    const pause = new Promise(resolve => { resume = resolve; });
    const hold = async route => { enter(); await pause; await route.continue(); };
    await page.route('**/api/services/config', hold);
    try {
      await page.getByTestId('ai-chat-send-btn').click();
      await Promise.race([checking, page.waitForTimeout(8000).then(() => { throw Error('missing preflight'); })]);
      await page.getByRole('navigation', { name: '主导航' }).getByRole('link', { name: '设置' }).click();
      assert.equal(posts.length, 2);
      assert.equal(await page.getByText('正在后台回答', { exact: true }).count(), 0);
    } finally { resume(); }
    await page.getByText('正在后台回答', { exact: true }).waitFor({ timeout: 8000 });
    await page.unroute('**/api/services/config', hold);
    await badge('正在回答');
    await notifications(['changed']);
    await page.getByRole('button', { name: '查看', exact: true }).click();
    await page.locator('[data-chat-row]').getByText(chat, { exact: true }).waitFor();
    assert.equal(posts.length, 3);
    const submission = posts[2];
    const sessionId = submission.sessionId;
    const message = submission.sessionWrite.messages.at(-1).id;
    const current = async () => (await read('ai/turns?submissionId=' + submission.submissionId)).turns[0];
    assert.equal((await current()).questionId, message);
    await page.goto(url + 'settings');
    const nav = page.getByRole('navigation', { name: '主导航' });
    await nav.locator('[aria-label="正在回答"]').waitFor();
    finishChat();
    await nav.locator('[aria-label="新回复"]').waitFor();
    await badge('新回复');
    await notifications(['changed']);
    assert.equal((await current()).unread, true);
    assert.deepEqual(stops, [task.requestId]);
    await nav.locator('a').filter({ has: page.locator('[aria-label="新回复"]') }).click();
    await page.getByTestId('ai-chat-input').waitFor();
    assert.notEqual(new URL(page.url()).searchParams.get('session'), sessionId);
    await openBackground(page, '新回复');
    await page.waitForURL(loc => loc.searchParams.get('session') === sessionId);
    await page.locator('[data-chat-row="' + message + '"]').waitFor();
    await page.locator('[data-chat-row]').getByText(chat, { exact: true }).waitFor();
    await wait(async () => !(await current()).unread);
    assert.equal((await current()).status, 'done');
    assert.equal(posts.length, 3);
    assert.equal(calls.length, 3);
    await badge('新回复', 'detached');
    await notifications(['read']);
    await snap('background-chat');
    console.log('PASS leave first chat during preflight, notice only after acceptance, unload and finish offscreen, both tabs and another device sync unread and read');

    const before = (await current()).session;
    await page.locator('summary[aria-label="回答操作"]').last().press('Enter');
    await page.getByRole('button', { name: '重新生成', exact: true }).click();
    await wait(() => !!failRetry);
    await badge('正在回答');
    await notifications(['changed']);
    await page.goto(url + 'settings');
    await nav.locator('[aria-label="正在回答"]').waitFor();
    failRetry();
    await badge('回答失败');
    await notifications(['changed']);
    await nav.locator('[aria-label="回答失败"]').waitFor();
    const failed = async () => (await read('ai/turns?submissionId=' + posts[3].submissionId)).turns[0];
    const record = await failed();
    assert.equal(record.status, 'failed');
    assert.equal(record.unread, true);
    assert.equal(record.session.revision, before.revision);
    assert.deepEqual(record.session.messages, before.messages);
    assert.equal(record.questionId, message);
    assert.equal(posts[3].sessionWrite, undefined);
    assert.equal(posts[3].retryMessageId, before.messages.at(-1).id);
    await nav.locator('a').filter({ has: page.locator('[aria-label="回答失败"]') }).click();
    await page.getByTestId('ai-chat-input').waitFor();
    assert.notEqual(new URL(page.url()).searchParams.get('session'), sessionId);
    await openBackground(page, '回答失败');
    const originalAnswer = before.messages.at(-1).id;
    assert.equal(record.retryMessageId, originalAnswer);
    const originalRow = page.locator('[data-chat-row="' + originalAnswer + '"]');
    await originalRow.getByText(/回答失败.*主模型/).waitFor();
    assert.equal(await page.locator('[data-chat-row="' + message + '"]').getByText(/回答失败/).count(), 0);
    await badge('回答失败', 'detached');
    await notifications(['read']);
    assert.equal((await failed()).unread, false);
    assert.equal(calls.length, 4);
    assert.equal(posts.length, 4);
    assert.deepEqual(stops, [task.requestId]);
    assert(!(await page.locator('body').innerText()).includes('private upstream message'));
    await snap('background-failed-retry');
    console.log('PASS revision-neutral failed retry, exact original answer and read broadcast to a sibling tab and independent device without duplicate POST');
    await originalRow.getByRole('button', { name: '重新回答', exact: true }).click();
    await page.getByText(branch, { exact: true }).waitFor();
    await wait(async () => (await current()).session.messages.length === 3);
    assert.equal(calls.length, 5);
    assert.equal(posts.length, 5);
    assert.equal(posts[4].retryMessageId, originalAnswer);
    assert.equal(posts[4].sessionWrite, undefined);
    const success = (await read('ai/turns?submissionId=' + posts[4].submissionId)).turns[0];
    assert.equal(success.retryMessageId, originalAnswer);
    assert.notEqual(success.messageId, originalAnswer);
    await page.locator('[data-chat-row="' + success.messageId + '"]').waitFor();
    assert.equal(await originalRow.count(), 0);
    assert.equal(await page.getByText(/回答失败.*主模型/).count(), 0);
    console.log('PASS retry from the failed receipt creates a second answer with no error on its branch');
  } finally {
    await sibling?.close();
    await peer?.close();
    upstream.closeAllConnections();
    upstream.close();
  }
}

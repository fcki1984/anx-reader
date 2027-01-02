// CHECK_SHELF_PROPOSALS=1 node scripts/cloud_browser_assistance.mjs
// All requests remain on the disposable loopback hub, browser and mock provider.
import assert from 'node:assert/strict';
import { once } from 'node:events';
import http from 'node:http';

export async function checkShelfProposals({ page, tab, button, read, api, headers, address, wait, snap }) {
  const post = (path, data) => api('POST', path, data, headers);
  const old = await post('groups', { name: '待整理' });
  await post('groups', { name: '空书夹' });
  for (const name of ['春日', '秋日']) {
    const result = await fetch(address + '/api/books/import?groupKey=' + old.groupKey, {
      method: 'POST',
      headers: { ...headers, 'X-Filename': encodeURIComponent(name + '.txt') },
      body: '第一章 ' + name + '\n不应进入模型的私有正文。',
    });
    assert.equal(result.status, 201);
  }
  const books = async () => (await read('books')).books;
  const before = await books();
  const a = before[0].bookKey,
    b = before[1].bookKey;
  const calls = [];
  let scenario = 'folders';
  const upstream = http.createServer(async (req, res) => {
    const chunks = [];
    for await (const part of req) chunks.push(part);
    const data = JSON.parse(Buffer.concat(chunks).toString());
    calls.push(data);
    const results = data.messages.filter((m) => m.role === 'tool').map((m) => JSON.parse(m.content));
    const message = { role: 'assistant', content: '请先查看整理方案。' };
    function invoke(name, args) {
      message.content = null;
      message.tool_calls = [
        {
          type: 'function',
          id: 'shelf-' + calls.length,
          function: { name, arguments: JSON.stringify(args) },
        },
      ];
    }
    const rename = { action: 'rename', name: '空书夹', newName: '留存' };
    const cleanup = { action: 'deleteEmpty', name: '待整理' };
    const move = (bookKey, name) => ({ action: 'move', bookKey, name });
    if (scenario === 'folders') {
      if (results.length === 0) invoke('bookshelf_lookup', { foldersOnly: true });
      if (results.length === 1) invoke('bookshelf_lookup', { groupKey: old.groupKey });
      if (results.length === 2)
        invoke('bookshelf_organize', {
          atomic: true,
          changes: [rename, move(a, '山水'), { action: 'ungroup', bookKey: b }, cleanup],
        });
    } else if (!results.length) {
      if (scenario === 'tags')
        invoke('apply_book_tags', {
          atomic: true,
          changes: [
            { action: 'create', name: '风景', color: '0099FF' },
            { action: 'set', bookKey: a, tags: ['风景', '初读'] },
            { action: 'set', bookKey: b, tags: ['初读'] },
          ],
        });
      if (scenario === 'merge')
        invoke('apply_book_tags', {
          atomic: true,
          changes: [{ action: 'merge', name: '初读', newName: '风景', color: '#6789ab' }],
        });
      if (scenario === 'cancel' || scenario === 'stale')
        invoke('bookshelf_organize', { atomic: true, changes: [move(a, '不应创建'), move(b, '不应创建')] });
    }
    res.setHeader('content-type', 'application/json; charset=utf-8');
    res.end(JSON.stringify({ choices: [{ message }] }));
  });
  upstream.listen(0, '127.0.0.1');
  await once(upstream, 'listening');
  try {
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
              model: 'dialog',
              models: ['dialog'],
              protocol: 'openai',
              baseUrl: 'http://127.0.0.1:' + upstream.address().port + '/v1',
            },
          ],
        },
      },
      headers,
    );
    await tab('AI 会话');
    const ai = page.getByTestId('ai-chat-input');
    const tools = page.locator('summary[aria-label^="工具"]').first();
    const confirm = button('确认整批应用');
    const plan = page.getByLabel('整批修改明细');
    const send = async (question) => {
      await ai.fill(question);
      await page.getByTestId('ai-chat-send-btn').click();
      await wait(async () => (await page.locator('summary').filter({ hasText: '待确认的修改' }).count()) > 0);
      if (!(await confirm.isVisible()))
        await page.locator('summary').filter({ hasText: '待确认的修改' }).last().click();
      await confirm.waitFor();
    };
    await tools.click();
    await page.getByText('书架与阅读历史', { exact: true }).click();
    await page.getByLabel('查看书架', { exact: true }).check();
    const organize = page.getByLabel('整理书架', { exact: true });
    await organize.check();
    await tools.click();
    await send('按书架分组整理，移出一本，清理空文件夹。');
    assert.equal(calls.length, 4);
    assert.deepEqual(calls[0].tools.map((t) => t.function.name).sort(), [
      'bookshelf_lookup',
      'bookshelf_organize',
    ]);
    assert.ok(
      calls[0].tools.find((t) => t.function.name === 'bookshelf_organize').function.parameters.properties
        .atomic,
    );
    const outputs = calls
      .at(-1)
      .messages.filter((m) => m.role === 'tool')
      .map((m) => JSON.parse(m.content));
    assert.deepEqual(outputs[0].folders.map((g) => g.name).sort(), ['待整理', '空书夹'].sort());
    assert.deepEqual(outputs[1].results.map((b) => b.bookKey).sort(), [a, b].sort());
    assert.deepEqual(outputs[2], { requiresConfirmation: true, count: 1 });
    assert.ok(!JSON.stringify(calls).includes('不应进入模型的私有正文'));
    assert.equal(await plan.locator('li').count(), 5);
    assert.ok((await plan.innerText()).includes('删除移空后的文件夹'));
    assert.deepEqual(await books(), before);
    await snap('folder-plan');
    await tools.click();
    await organize.uncheck();
    assert.ok(await confirm.isDisabled());
    await organize.check();
    await tools.click();
    await confirm.click();
    await wait(async () => (await read('groups')).groups.some((g) => g.name === '山水'));
    const folders = (await read('groups')).groups;
    assert.ok(!folders.some((g) => g.name === '待整理'));
    assert.ok(folders.some((g) => g.name === '留存'));
    assert.equal(
      (await books()).find((k) => k.bookKey === a).groupKey,
      folders.find((g) => g.name === '山水').groupKey,
    );
    assert.equal((await books()).find((k) => k.bookKey === b).groupKey, 'group:root');
    console.log(
      'PASS real read-only folder/book grants, model receives only count, no body or implicit write, disable proposal before approval, apply 5 changes together',
    );
    await page.getByText('已应用', { exact: true }).first().waitFor({ state: 'attached' });
    await tools.click();
    await page.getByLabel('查看书架', { exact: true }).uncheck();
    await organize.uncheck();
    await page.getByText('查询与调整标签', { exact: true }).click();
    await page.getByLabel('调整标签', { exact: true }).check();
    await tools.click();
    scenario = 'tags';
    await send('给这两本书整理标签。');
    assert.deepEqual(
      calls.at(-2).tools.map((t) => t.function.name),
      ['apply_book_tags'],
    );
    assert.deepEqual((await read('tags')).tags, []);
    const rows = (await read('ai/sessions')).sessions
      .flatMap((s) => s.messages)
      .flatMap((m) => m.proposals ?? []);
    assert.ok(rows.some((p) => p.shelfBatch && p.tool === 'apply_book_tags'));
    assert.ok(rows.every((p) => !p.args && !p.version));
    await snap('tags-plan');
    await confirm.click();
    await wait(async () => (await read('tags')).tags.length === 2);
    assert.equal((await books()).find((k) => k.bookKey === a).tagKeys.length, 2);
    assert.equal((await books()).find((k) => k.bookKey === b).tagKeys.length, 1);
    console.log(
      'PASS separate tag editor grant, no read tools, no private arguments in chat response, set two complete lists',
    );
    await page.getByText('已应用', { exact: true }).nth(1).waitFor({ state: 'attached' });
    scenario = 'merge';
    await send('全库合并标签，将初读移入风景，再给风景改色。');
    const merge = await plan.last().innerText();
    assert.ok(
      merge.includes('全库合并标签') && merge.includes('2 本') && merge.includes('目标标签改色为 #6789AB'),
    );
    assert.equal((await read('tags')).tags.length, 2);
    assert.ok(!JSON.stringify(calls.at(-1)).includes('目标标签改色为'));
    await snap('merge-plan');
    await confirm.click();
    await wait(async () => (await read('tags')).tags.length === 1);
    const [target] = (await read('tags')).tags;
    assert.equal(target.name, '风景');
    assert.equal(target.colorValue, 0xff6789ab);
    assert.equal(target.bookCount, 2);
    assert.ok((await books()).every((b) => b.tagKeys.length === 1 && b.tagKeys[0] === target.tagKey));
    await page.getByText('已应用', { exact: true }).nth(2).waitFor({ state: 'attached' });
    console.log('PASS explicit global merge, target recolor and deduplication after separate confirmation');
    await tools.click();
    await page.getByLabel('调整标签', { exact: true }).uncheck();
    await organize.check();
    await tools.click();
    scenario = 'cancel';
    await send('再列一份备选分组方案。');
    await button('取消整批').click();
    await page.getByText('已取消', { exact: true }).first().waitFor({ state: 'attached' });
    assert.ok(!(await read('groups')).groups.some((g) => g.name === '不应创建'));
    scenario = 'stale';
    await send('重新提出书架分组方案。');
    await api('PATCH', 'books/' + encodeURIComponent(b), { title: '另一端的新标题' }, headers);
    const rejected = page.waitForResponse((r) => r.url().endsWith('/api/ai/proposals') && r.status() === 409);
    await confirm.click();
    await rejected;
    await page.getByText('提议或原内容已变化，请刷新后核对。', { exact: true }).waitFor();
    assert.ok(!(await read('groups')).groups.some((g) => g.name === '不应创建'));
    assert.equal((await books()).find((k) => k.bookKey === b).title, '另一端的新标题');
    await snap('stale-plan');
    console.log('PASS cancellation and concurrent book change reject the full batch with no folder created');
  } finally {
    upstream.closeAllConnections();
    upstream.close();
  }
}

// CHECK_FLAT_THOUGHTS=1 node scripts/cloud_browser_assistance.mjs
// Each run owns a disposable loopback library and a local SSE fixture.
import assert from 'node:assert/strict';
import { createServer } from 'node:http';
import { once } from 'node:events';

export async function checkFlatThoughts({ page, read, api, headers, address, wait, snap, url, freshReader }) {
  const calls = [];
  const upstream = createServer(async (req, res) => {
    const chunks = [];
    for await (const chunk of req) chunks.push(chunk);
    calls.push(JSON.parse(Buffer.concat(chunks).toString()));
    res.writeHead(200, { 'content-type': 'text/event-stream; charset=utf-8' });
    const text = calls.length === 1 ? '我看到一盏灯。' : '又一盏灯。';
    res.end('data: ' + JSON.stringify({ choices: [{ delta: { content: text } }] }) + '\n\ndata: [DONE]\n\n');
  });
  upstream.listen(0, '127.0.0.1');
  await once(upstream, 'listening');
  let peer;
  try {
    page.setDefaultTimeout(12000);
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
    const path = 'books/' + encodeURIComponent(book) + '/notes';
    const original = { type: 'thought', cfi: 'anchor', chapter: '第一章', content: '窗前的灯光明亮。' };
    const post = data => api('POST', path, { ...original, ...data }, headers);
    const first = await post({ readerNote: '第一条想法' });
    const ai = await post({ readerNote: '岸上的灯一直亮着。', replyTo: first.thoughtId, isAi: true });
    const mine = await post({ readerNote: '灯是为谁亮的？', replyTo: ai.thoughtId });
    await post({ readerNote: '其他选文', cfi: 'other' });
    await page.goto(url + 'notes');
    const search = page.getByPlaceholder('搜索摘录、想法、书名或章节…');
    await search.fill('灯');
    const hit = key => page.locator('[data-message-hit="' + key + '"]');
    await hit(mine.noteKey).waitFor();
    await page.getByText('3 条消息 · 匹配 2 条').waitFor();
    await snap('message-hits');
    await hit(ai.noteKey).click();
    const flow = page.getByRole('dialog', { name: '这段的讨论' });
    const messages = flow.locator('[data-thread-note]');
    const row = key => flow.locator('[data-thread-note="' + key + '"]');
    const button = name => flow.getByRole('button', { name, exact: true });
    const input = flow.getByTestId('thought-input');
    await input.waitFor();
    assert.equal(await flow.locator('[data-selected]').getAttribute('data-thread-note'), ai.noteKey);
    assert.deepEqual(await messages.evaluateAll(rows => rows.map(n => n.dataset.threadNote)), [first, ai, mine].map(n => n.noteKey));
    assert.equal(await button('回复').count(), 0);
    await snap('flat-legacy-messages');
    await button('关闭想法面板').click();
    assert.equal(await search.inputValue(), '灯');
    await hit(mine.noteKey).click();
    assert.equal(await flow.locator('[data-selected]').getAttribute('data-thread-note'), mine.noteKey);
    const send = async text => {
      await input.fill(text);
      await button('发送想法').click();
      await wait(async () => await input.inputValue() === '');
      await messages.getByText(text, { exact: true }).waitFor();
    };
    await send('我想到另一处。');
    await send('第二次想到。');
    assert.equal(calls.length, 0);
    await button('邀请 AI 讨论').click();
    assert.equal(await button('发送想法').isDisabled(), true);
    await send('@AI 第二处写了什么？');
    await flow.getByText('我看到一盏灯。', { exact: true }).waitFor();
    assert.equal(calls.length, 1);
    assert.equal(await messages.count(), 7);
    await snap('flat-sequence');
    const more = async key => row(key).locator('.anx-thought-more').click();
    await more(ai.noteKey);
    await button('编辑').click();
    await row(ai.noteKey).locator('textarea').fill('手动改写的回答。');
    await button('保存').click();
    await flow.getByText('手动改写的回答。', { exact: true }).waitFor();
    await more(first.noteKey);
    await button('删除').click();
    await flow.getByText('只删除这条消息？').waitFor();
    await button('删除').click();
    await row(first.noteKey).waitFor({ state: 'detached' });
    assert.equal(calls.length, 1);
    const started = Date.now();
    await send('@AI 再看一次？');
    await flow.getByText('又一盏灯。', { exact: true }).waitFor();
    assert(Date.now() - started < 9000, 'invitation must flush the current changes without waiting for undo timeout');
    assert.equal(calls.length, 2);
    const prompt = JSON.stringify(calls[1].messages);
    for (const text of ['手动改写的回答。', '灯是为谁亮的？', '我想到另一处。', '第二次想到。', '@AI 第二处写了什么？', '我看到一盏灯。', '@AI 再看一次？', original.content])
      assert.equal(prompt.split(text).length, 2, text);
    assert(!/第一条想法|岸上的灯一直亮着|其他选文|replyTo/.test(prompt));
    const saved = (await read(path)).notes.filter(n => n.cfi === 'anchor');
    assert.equal(saved.length, 8);
    assert.equal(saved.find(n => n.noteKey === mine.noteKey).serverSeq, mine.serverSeq);
    assert.equal(saved.find(n => n.noteKey === ai.noteKey).readerNote, '手动改写的回答。');
    assert(saved.filter(n => !n.isAiThought && n.noteKey !== mine.noteKey).every(n => !n.replyTo));
    peer = await freshReader();
    await peer.goto(url + 'notes?' + new URLSearchParams({ book, thought: mine.thoughtId }));
    await peer.locator('[data-selected][data-thread-note="' + mine.noteKey + '"]').waitFor();
    assert.equal(await peer.locator('[data-reader-discussion] [data-thread-note]').count(), 8);
    assert.equal(calls.length, 2);
    console.log('PASS exact search hits, legacy messages, consecutive posts, AI, isolated edit and delete, immediate invitation, fresh client');
  } finally {
    await peer?.close();
    upstream.closeAllConnections();
    upstream.close();
  }
}

// THOUGHT_PANES=1 node scripts/cloud_browser_epub_reference.mjs
export async function checkThoughtPanes({ page, ready, choose, click, shot, notes, writes, origin, cfi }) {
  const button = name => page.getByRole('button', { name, exact: true });
  const selectEpub = async index => {
    await page.locator('iframe').nth(index).evaluate(frame => {
      const w = frame.contentWindow;
      const doc = w.reader.view.renderer.getContents()[0].doc;
      const text = doc.querySelector('p').firstChild;
      const selection = doc.getSelection();
      const range = doc.createRange();
      range.setStart(text, 2);
      range.setEnd(text, 8);
      selection.removeAllRanges();
      selection.addRange(range);
      doc.dispatchEvent(new w.PointerEvent('pointerup', { bubbles: true }));
    });
    await button('写想法').click();
  };
  const selectPdf = async () => {
    const target = page.locator('[data-pdf-page="2"] [data-pdf-offset]').first();
    await target.evaluate(el => {
      const range = document.createRange();
      range.setStart(el.firstChild, 0);
      range.setEnd(el.firstChild, 4);
      getSelection().removeAllRanges();
      getSelection().addRange(range);
      el.dispatchEvent(new MouseEvent('mouseup', { bubbles: true }));
    });
    await page.locator('[data-pdf-selection]').getByRole('button', { name: '写想法' }).click();
  };
  const post = async (book, label) => {
    await page.getByTestId('thought-input').fill(label);
    await button('发送想法').click();
    await page.locator('[data-thread-note]').getByText(label, { exact: true }).waitFor();
    assert.equal(notes.at(-1).bookKey, book);
    assert.equal(notes.at(-1).replyTo, undefined);
    const panel = page.locator('.anx-thought-panel');
    assert(await panel.evaluate(n => n.scrollWidth <= n.clientWidth + 1));
  };
  const search = async (book, title) => {
    await post(book, '需要精确定位的想法');
    const key = notes.at(-1).noteKey;
    await post(book, '最近的一条消息');
    await button('笔记').click();
    await page.getByLabel('搜索本书笔记').fill('精确定位');
    await page.locator('[data-message-hit="' + key + '"]').click();
    await page.locator('[data-selected][data-thread-note="' + key + '"]').waitFor();
    assert.equal(await page.locator('[data-thread-note]').count(), book === 'pdf' ? 3 : 2);
    await shot(title + '-thought-hit');
    await button('关闭想法面板').click();
    assert.equal(await page.getByLabel('搜索本书笔记').inputValue(), '精确定位');
  };
  await choose(true);
  const position = await cfi(0);
  await selectEpub(1);
  await post('other', '对照译本的想法');
  await shot('epub-reference-thought');
  const dialog = page.getByRole('dialog', { name: '参考书想法' });
  await dialog.locator('.anx-thought-more').click();
  await button('删除').click();
  await dialog.getByText('只删除这条消息？').waitFor();
  await button('删除').click();
  await dialog.getByRole('button', { name: /撤销/ }).click();
  await dialog.getByText('对照译本的想法').waitFor();
  await button('关闭想法面板').click();
  await page.waitForFunction(() => {
    const frame = document.querySelectorAll('iframe')[1];
    const badge = frame?.contentWindow.reader.view.shadowRoot.querySelector('#anx-thoughts button');
    if (!badge) return false;
    badge.click();
    return true;
  });
  await page.locator('[data-thread-note]').getByText('对照译本的想法').waitFor();
  await post('other', '点击参考窗角标后续写');
  await button('关闭想法面板').click();
  await click('更换参考书');
  await page.getByRole('dialog', { name: '并排阅读' }).getByRole('button', { name: /引文图册/ }).click();
  await page.getByLabel('参考页码').fill('2');
  await page.getByLabel('参考页码').press('Enter');
  await selectPdf();
  await post('pdf', '参考图册的想法');
  await shot('pdf-reference-thought');
  await button('关闭想法面板').click();
  assert.equal(await cfi(0), position);
  assert(!writes.some(w => w.book !== 'main'));
  await click('结束并排阅读');
  await ready(0);
  await selectEpub(0);
  await search('main', 'epub');
  await page.goto(origin + '/read/pdf');
  await page.locator('[data-pdf-page="1"] canvas').waitFor();
  await page.getByLabel('跳转页码').fill('2');
  await page.getByLabel('跳转页码').press('Enter');
  await selectPdf();
  await page.locator('[data-thread-note]').getByText('参考图册的想法').waitFor();
  await search('pdf', 'pdf');
}

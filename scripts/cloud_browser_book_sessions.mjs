// Reuse the temporary service, actual books and mock provider from cloud_browser_chat_capture.
import assert from 'node:assert/strict';
import { readFile } from 'node:fs/promises';

export async function checkBookSessions({
  page,
  api,
  read,
  headers,
  key,
  epubKey,
  wait,
  snap,
  open,
  ai,
  hits,
}) {
  const calls = hits.length;
  const original = (await read('ai/sessions')).sessions.find((s) => s.bookKey === key);
  const epub = (await read('ai/sessions')).sessions.find((s) => s.bookKey === epubKey);
  const extra = 'local-pdf-extra';
  const create = (id, bookKey, archived = false) =>
    api(
      'PUT',
      'ai/sessions/' + id,
      {
        bookKey,
        revision: 0,
        title: '另一场讨论',
        customTags: ['岸边'],
        archived,
        messages: [
          { id: 'one', role: 'user', content: '请问灯塔在哪？' },
          {
            id: 'two',
            role: 'assistant',
            content: '海岬旁。',
            citations: [
              {
                index: 1,
                bookKey,
                bookTitle: '合成书',
                chapter: '潮汐表',
                excerpt: '东面有灯塔。',
                locator: '',
              },
            ],
          },
        ],
      },
      headers,
    );
  await create(extra, key);
  await create('local-epub-extra', epubKey);
  await create('local-archived', key, true);
  const manage = page.getByRole('button', { name: '管理本书会话', exact: true });
  const picker = page.getByLabel('本书对话', { exact: true });
  const input = page.getByTestId('inbook-ai-input');
  const dialog = page.getByRole('dialog', { name: '管理本书对话', exact: true });
  const row = (id) => dialog.locator('[data-chat-session="' + id + '"]');
  const action = (scope, name) => scope.getByRole('button', { name, exact: true });
  await wait(async () => (await picker.locator('option[value="' + extra + '"]').count()) === 1);
  assert.equal(await picker.locator('option').count(), 3);
  assert.equal(await picker.inputValue(), original.id);
  await input.fill('原会话留在这里');
  await manage.click();
  await dialog.waitFor();
  assert.equal(await dialog.locator('[data-chat-session]').count(), 2);
  assert.equal(await row(epub.id).count(), 0);
  assert.equal(await row('local-archived').count(), 0);
  assert.equal(await dialog.getByText('清理普通对话').count(), 0);
  assert.equal(await dialog.getByText('归档', { exact: true }).count(), 0);
  const search = dialog.getByLabel('搜索本书对话');
  for (const term of ['讨论', '灯塔', '海岬', '潮汐表', '岸边']) {
    await search.fill(term);
    assert.equal(await dialog.locator('[data-chat-session]').count(), 1, term);
    await row(extra).waitFor();
  }
  await search.fill('');
  await dialog.getByLabel('按对话标签筛选').selectOption('tag:岸边');
  assert.equal(await dialog.locator('[data-chat-session]').count(), 1);
  await dialog.getByLabel('按对话标签筛选').selectOption('');
  const active = row(original.id);
  await action(active, '管理会话 ' + original.title).click();
  await action(active, '置顶').click();
  await action(active, '取消置顶').waitFor();
  await snap('book-sessions');
  await action(active, '标题与标签').click();
  const editor = page.getByRole('dialog', { name: '标题与标签', exact: true });
  await editor.getByLabel('对话标题').fill('航海记录');
  await editor.getByLabel('对话标签').fill('观察、灯光');
  await action(editor, '保存').click();
  await editor.waitFor({ state: 'detached' });
  await action(active, '航海记录').waitFor();
  const renamed = (await read('ai/sessions')).sessions.find((s) => s.id === original.id);
  assert(renamed.pinned);
  assert.deepEqual(renamed.customTags, ['观察', '灯光']);
  await action(active, '关闭更多').click();
  await action(dialog, '置顶').first().click();
  assert.equal(await dialog.locator('[data-chat-session]').count(), 1);
  await action(dialog, '最近').click();
  const file = page.waitForEvent('download');
  await action(active, '管理会话 航海记录').click();
  await action(active, '复制与导出').click();
  await action(active, '导出 Markdown').click();
  const download = await file;
  const markdown = await readFile(await download.path(), 'utf8');
  assert.equal(download.suggestedFilename(), '航海记录.md');
  for (const text of ['# 航海记录', '观察、灯光', '已附图片', '附图 1 张']) assert(markdown.includes(text));
  assert(
    !markdown.includes('灯塔在哪') && !markdown.includes('base64') && !markdown.includes('原会话留在这里'),
  );
  await action(active, '关闭更多').click();
  await action(row(extra), '另一场讨论').click();
  await wait(async () => (await picker.inputValue()) === extra);
  assert.equal(await input.inputValue(), '');
  await input.fill('另一个话题里的草稿');
  await manage.click();
  await action(row(extra), '管理会话 另一场讨论').click();
  await action(row(extra), '删除').click();
  await action(row(extra), '取消').click();
  assert((await read('ai/sessions')).sessions.some((s) => s.id === extra));
  await action(row(extra), '删除').click();
  await action(row(extra), '删除会话').click();
  await dialog.waitFor({ state: 'detached' });
  assert.equal(await picker.inputValue(), '');
  assert.equal(await input.inputValue(), '');
  await picker.selectOption(original.id);
  assert.equal(await input.inputValue(), '原会话留在这里');
  assert(!(await page.evaluate(() => JSON.stringify(localStorage))).includes('另一个话题里的草稿'));
  const all = (await read('ai/sessions?archived=true')).sessions;
  assert(!all.some((s) => s.id === extra));
  for (const id of ['local-epub-extra', 'local-archived', original.id, epub.id])
    assert(all.some((s) => s.id === id));
  console.log(
    'PASS PDF search by title, chapter, text and tags, pin, rename, export, cancel and confirm deletion; only this book, no draft loss',
  );
  await page.getByRole('status').filter({ hasText: '会话已删除' }).getByRole('button', { name: '撤销' }).click();
  await wait(async () => (await read('ai/sessions')).sessions.some(
    (item) => item.bookKey === key && item.title === '另一场讨论' && item.id !== extra));
  const recovered = (await read('ai/sessions')).sessions.filter(
    (item) => item.bookKey === key && item.title === '另一场讨论');
  assert.equal(recovered.length, 1);
  assert.notEqual(recovered[0].id, extra);
  assert.equal(recovered[0].messages.at(-1).content, '海岬旁。');
  assert.equal(await picker.inputValue(), original.id);
  assert.equal(await input.inputValue(), '原会话留在这里');
  console.log('PASS undo restores exactly the deleted transcript under a fresh identity, current draft unchanged');
  await open(epubKey);
  await page.waitForFunction(
    () => document.querySelector('iframe')?.contentWindow.reader?.view?.lastLocation?.cfi,
  );
  await ai();
  await manage.click();
  await row(epub.id).waitFor();
  await row('local-epub-extra').waitFor();
  assert.equal(await row(original.id).count(), 0);
  await search.fill('海岬');
  await row('local-epub-extra').waitFor();
  await snap('epub-sessions');
  await action(row('local-epub-extra'), '另一场讨论').click();
  await wait(async () => (await picker.inputValue()) === 'local-epub-extra');
  assert.equal(hits.length, calls);
  console.log(
    'PASS EPUB selects its own matching same-title conversation and management sends no model requests',
  );
}

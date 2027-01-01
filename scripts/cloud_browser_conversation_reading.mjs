// Run through cloud_browser_comic_shelf.mjs on loopback with synthetic files only.
import assert from 'node:assert/strict';
import { makePdf } from './cloud_browser_pdf_fixture.mjs';
import { makeEpub } from './cloud_browser_epub_fixture.mjs';

export async function checkConversationReading({ page, origin, book, comic, snap }) {
  const epub = makeEpub('海潮与灯塔');
  const pdf = makePdf();
  const books = [
    { ...book, filePath: 'a.epub', fileSha256: 'epub-v1', lastReadPosition: 'epubcfi(/6/4!/4/2/1:120)' },
    {
      ...book,
      bookKey: 'pdf',
      format: 'pdf',
      filePath: 'p.pdf',
      fileSha256: 'testsha',
      fileSizeBytes: pdf.length,
      lastReadPosition: 'pdf-page:2',
    },
    { ...book, bookKey: 'missing', hasFile: false },
    { ...book, bookKey: 'deleted', isDeleted: true },
    { ...comic, lastReadPosition: 'cbz:1:3:5:0' },
  ];
  const sessions = ['epub', 'pdf', 'missing', 'deleted', 'comic', 'absent', 'global', 'newer'].map((id) => ({
    id,
    bookKey: id === 'global' ? null : id === 'newer' ? 'epub' : id,
    title: '讨论 · ' + id,
    revision: 1,
    scope: id === 'epub' ? 'current_chapter' : 'whole_book',
    updatedAtMs: id === 'newer' ? 100 : 10,
    messages: [
      { role: 'user', id: 'u', content: '信寄给了谁？' },
      { role: 'assistant', id: 'a', content: '灯塔守望者 · ' + id },
    ],
  }));
  let changed;
  const sends = [];
  await page.route(origin + '/api/**', (route) => {
    const req = route.request(),
      url = new URL(req.url()),
      path = url.pathname;
    const json = (data) => route.fulfill({ json: data });
    if (path === '/api/books') return json({ books: books.filter((b) => !b.isDeleted) });
    if (path === '/api/ai/sessions') return json({ sessions });
    if (path.startsWith('/api/ai/') && req.method() !== 'GET') sends.push(path);
    if (path === '/api/services/config')
      return json({
        ai: {
          activeProviderId: 'test',
          providers: [
            { id: 'test', name: '本地样例', model: 'test', protocol: 'openai', baseUrl: origin + '/unused' },
          ],
        },
        translate: {
          provider: 'ai',
          baseUrl: '',
          sourceLang: 'auto',
          targetLang: 'zh',
          defaultMode: 'off',
          stackedMobile: true,
        },
        tts: { engine: 'browser', baseUrl: '', voice: '', speed: 1 },
      });
    const target = books.find((b) => path === '/api/books/' + b.bookKey);
    if (target) return json({ ...target, ...changed });
    if (path.endsWith('.epub')) return route.fulfill({ body: epub, contentType: 'application/epub+zip' });
    if (path.endsWith('.pdf') || path === '/api/pdf/pdf/block/0')
      return route.fulfill({
        body: pdf,
        contentType: 'application/pdf',
        headers: { etag: '"testsha-0-' + pdf.length + '"' },
      });
    if (path.endsWith('/preferences')) return json({ verified: true, values: {}, revision: '1' });
    if (path.endsWith('/progress'))
      return json({ ...books.find((b) => path.includes('/' + b.bookKey + '/')), ...req.postDataJSON() });
    if (path === '/api/pdf/engines') return json({ engines: [] });
    if (path.endsWith('/corrections')) return json({ items: [] });
    return route.fallback();
  });
  const button = (name) => page.getByRole('button', { name, exact: true });
  const chip = page.locator('button.anx-composer-book');
  const draft = page.getByTestId('ai-chat-input');
  const go = async (id) => {
    await page.goto(origin + '/ai?session=' + id);
    await page.getByText('灯塔守望者 · ' + id, { exact: true }).waitFor();
    await draft.fill('未发出的草稿 · ' + id);
  };
  const inBook = async (id) => {
    await page.getByTestId('inbook-ai-input').waitFor();
    await page.waitForFunction(
      (id) => document.querySelector('[data-testid="inbook-ai-input"]')?.value === '未发出的草稿 · ' + id,
      id,
    );
    assert.equal(await page.getByLabel('本书对话', { exact: true }).inputValue(), id);
    assert.equal(await chip.count(), 0);
    assert.equal(new URL(page.url()).searchParams.has('cfi'), false);
  };
  await go('epub');
  await chip.waitFor();
  await snap('14-conversation');
  await button('回到书内继续').click();
  await inBook('epub');
  await page.waitForFunction(() =>
    document.querySelector('iframe')?.contentWindow.reader?.view.lastLocation?.cfi.startsWith('epubcfi(/6/4'),
  );
  await snap('15-epub');
  await page.getByTestId('inbook-ai-input').fill('回到原会话继续写');
  await button('返回对话').click();
  await page.waitForURL('**/ai?session=epub');
  await page.waitForFunction(
    () => document.querySelector('[data-testid="ai-chat-input"]')?.value === '回到原会话继续写',
  );
  await go('pdf');
  await chip.click();
  await inBook('pdf');
  await page.locator('[data-pdf-page="2"] canvas').waitFor();
  await page.getByText(/PDF · 第 2 \/ 2 页/).waitFor();
  await snap('16-pdf');
  await go('comic');
  await chip.click();
  await page.locator('[data-comic-page="3"] img').waitFor();
  await page.getByTitle('返回对话').click();
  await page.waitForURL('**/ai?session=comic');
  await page.waitForFunction(
    () => document.querySelector('[data-testid="ai-chat-input"]')?.value === '未发出的草稿 · comic',
  );
  for (const id of ['absent', 'global', 'deleted', 'missing']) {
    await go(id);
    assert.equal(await chip.count(), 0);
    assert.equal(await button('回到书内继续').count(), 0);
  }
  for (const [delta, message] of [
    [{ fileSha256: 'replacement' }, '原件版本已变化'],
    [{ isDeleted: true }, '这本书已移至回收站'],
  ]) {
    await go('epub');
    changed = delta;
    await chip.click();
    await page.getByText(message, { exact: false }).waitFor();
    assert.equal(await page.locator('iframe').count(), 0);
    assert.equal(await page.getByTestId('inbook-ai-input').count(), 0);
    await button('返回对话').click();
    await page.waitForURL('**/ai?session=epub');
    await page.waitForFunction(
      () => document.querySelector('[data-testid="ai-chat-input"]')?.value === '未发出的草稿 · epub',
    );
    changed = undefined;
  }
  await page.setViewportSize({ width: 320, height: 780 });
  await button('会话列表').click();
  await page.getByTestId('ai-new-session-btn').click();
  await page.waitForURL('**/ai?session=');
  await page.locator('.anx-chat-add > summary').click();
  await page.getByTestId('ai-book-select').selectOption('pdf');
  await draft.fill('新对话关联另一册');
  await draft.click();
  await snap('17-new-association');
  await chip.click();
  await page.waitForFunction(
    () => document.querySelector('[data-testid="inbook-ai-input"]')?.value === '新对话关联另一册',
  );
  assert.equal(await page.getByLabel('本书对话', { exact: true }).inputValue(), '');
  assert.equal(new URL(page.url()).pathname, '/read/pdf');
  await snap('18-new-draft');
  assert.deepEqual(sends, []);
  console.log(
    'PASS conversation links, same-title EPUB chapter 2 and PDF page 2, exact thread and draft, CBZ page 3 and return, 320px new associated draft, absent/deleted/changed/missing safeguards, no sends',
  );
}

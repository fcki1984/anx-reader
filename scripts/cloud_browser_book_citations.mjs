// CHECK_READING_TOOLS=1 node scripts/cloud_browser_assistance.mjs
// Set CHECK_CITATION_PDF=1 as well when local Poppler is available.
import assert from 'node:assert/strict';
import { execFileSync } from 'node:child_process';
import { setTimeout as delay } from 'node:timers/promises';
import { makePdf } from './cloud_browser_pdf_fixture.mjs';
import { makeEpub } from './cloud_browser_epub_fixture.mjs';
import { revealReaderToolbar } from './cloud_browser_reader_tools.mjs';

function fixture(main) {
  return execFileSync(
    'python3',
    [
      '-c',
      `
import io, sys, zipfile
original = zipfile.ZipFile(io.BytesIO(sys.stdin.buffer.read()))
buf = io.BytesIO()
main = sys.argv[1] == "main"
with zipfile.ZipFile(buf, "w", compression=zipfile.ZIP_DEFLATED) as z:
 for name in original.namelist():
  value = original.read(name)
  if main and name == 'toc.xhtml':
   value = value.decode().replace('<li><a href="b.xhtml">Second</a></li>',
    '<li><a href="a.xhtml#two">Second</a></li><li><a href="a.xhtml#three">Third</a></li>')
  if name == ('a.xhtml' if main else 'b.xhtml'):
   text = value.decode()
   body = ('<p>' + 'FIRST_ONLY ' * 920 + '</p><h2 id="two">SECOND_ONLY</h2><p>' + 'read here ' * 320 +
    '</p><h2 id="three">THIRD_ONLY</h2><p>' + 'last ' * 1700 + '</p>') if main else (
     '<p>Beta evidence 山中鸟鸣 in another volume.</p><p>' + 'Source context ' * 1200 + '</p>')
   value = text[:text.index('<body>')+6] + body + '</body></html>'
  z.writestr(name,value)
sys.stdout.buffer.write(buf.getvalue())
`,
      main ? 'main' : 'source',
    ],
    { input: makeEpub('Unrelated', '', main ? 'Alpha' : 'Beta') },
  );
}

export async function checkBookCitations({
  page,
  width,
  address,
  headers,
  url,
  read,
  api,
  wait,
  snap,
  ask,
  calls,
}) {
  const upload = async (name, body, ext = '.epub') => {
    const response = await fetch(address + '/api/books/import', {
      method: 'POST',
      headers: { ...headers, 'x-filename': name + ext },
      body,
    });
    assert.equal(response.status, 201);
    return (await response.json()).bookKey;
  };
  const main = await upload('Alpha', fixture(true)),
    source = await upload('Beta', fixture(false));
  const book = (key) => read('books/' + encodeURIComponent(key));
  const indexed = async (key) =>
    (await read('search?scope=passages&bookKey=' + encodeURIComponent(key))).status.indexedBooks;
  const index = async (key) => {
    const fileSha256 = (await book(key)).fileSha256;
    await api('POST', 'search/reindex', { background: true, bookKey: key, fileSha256 }, headers);
    await wait(async () => (await indexed(key)) === 1);
  };
  let encoder;
  if (process.env.CHECK_ADDITIONAL_INDEX) {
    await index(source);
    const status = await read('search/semantic');
    encoder = status.selected;
    assert(encoder && status.models.find((m) => m.key === encoder)?.available);
    await api('POST', 'search/semantic', { action: 'build', model: encoder, bookKey: source }, headers);
    await wait(async () => {
      const state = await read('search/semantic?bookKey=' + encodeURIComponent(source));
      return state.models.find((m) => m.key === encoder)?.readyBooks === 1;
    });
  }
  const { ai: current } = await read('services/config');
  await api('PUT', 'services/config', {
    ai: { ...current, taskDefaults: { ...current.taskDefaults, bookAgent: { id: 'test', model: 'locator' } } },
  }, headers);
  const position = async (key) => (await book(key)).lastReadPosition;
  const writes = [],
    requests = [];
  page.on('request', (req) => {
    const path = new URL(req.url()).pathname;
    if (path.endsWith('/progress')) writes.push(decodeURIComponent(path));
    if (path === '/api/ai/chat/stream') requests.push(req.postDataJSON());
  });
  await width(1360);
  await page.goto(url + 'read/' + encodeURIComponent(main));
  await page.waitForFunction(
    () => document.querySelector('iframe')?.contentWindow.reader?.view?.lastLocation,
  );
  const title = (name) => page.getByTitle(name, { exact: true });
  const ai = page.getByTestId('inbook-ai-input');
  async function chapter(name) {
    await title('目录与书签').click();
    await page.locator('aside').getByText(name, { exact: true }).filter({ visible: true }).click();
    await page.waitForFunction(
      (name) =>
        document.querySelector('iframe').contentWindow.reader.view.lastLocation.tocItem?.label === name,
      name,
    );
    // A TOC heading can sit on the right page of a spread whose left
    // page still shows the previous chapter. Move inside the chapter, then
    // verify the reading position again after opening the sidebar reflows it.
    const before = await page.evaluate(() => document.querySelector('iframe').contentWindow.reader.view.lastLocation.cfi);
    await revealReaderToolbar(page);
    await title('下一页 (→)').click();
    await page.waitForFunction(([name, old]) => {
      const current = document.querySelector('iframe').contentWindow.reader.view.lastLocation;
      return current.cfi !== old && current.tocItem?.label === name;
    }, [name, before]);
    await revealReaderToolbar(page);
    await title('书内 AI 对话').click();
    await wait(() => ai.isEnabled());
    await page.locator('[data-reader-toolbar]').getByText(name, { exact: true }).first().waitFor();
  }
  async function send(label, question, target = source) {
    ask(label, target);
    await ai.click();
    assert(await ai.evaluate((el) => document.activeElement === el));
    const draft = await ai.inputValue();
    await ai.press('End');
    await page.keyboard.insertText(question);
    assert.equal(await ai.inputValue(), draft + question);
    await page.getByTestId('inbook-ai-send-btn').click();
    await page
      .getByText('完成模拟操作·' + label, { exact: true })
      .last()
      .waitFor();
    await wait(async () => (await ai.isEnabled()) && !(await ai.inputValue()));
    return requests.at(-1);
  }
  await chapter('Third');
  const long = await send('long-chapter', '本章说了什么？');
  const modelLong = JSON.stringify(calls.at(-1).messages);
  console.log('Third chapter', long.chapterTitle, long.chapterText?.length, long.chapterText?.slice(0, 20));
  await chapter('Second');
  const tools = page.locator('summary[aria-label^="工具"]').first();
  await tools.click();
  await page.getByLabel('书内搜索', { exact: true }).check();
  await tools.click();
  async function selectSource(name) {
    await page.locator('.anx-chat-add > summary').click();
    await page.getByRole('button', { name: '选书', exact: true }).click();
    const picker = page.getByRole('dialog', { name: '选书', exact: true });
    await picker.getByLabel('搜索书名或作者').fill(name);
    await picker.getByRole('checkbox', { name: new RegExp(name) }).check();
    assert.equal(await picker.getByRole('checkbox').count(), 1);
    assert.equal(await picker.locator('select').count(), 0);
    if (name === 'Beta') await snap('additional-book-choice');
    await picker.getByRole('button', { name: '确认 · 1' }).click();
    await page.getByRole('button', { name: '移除《' + name + '》' }).waitFor();
  }
  if (!encoder) {
    await selectSource('Beta');
    const before = calls.length;
    await send('other-unindexed', '查另一本书里写到了什么鸟');
    await page.locator('[aria-label=工具过程]').filter({ hasText: '书内搜索 · 未建索引' }).waitFor();
    assert.equal(await page.getByTestId('inbook-ai-citation-1').count(), 0);
    assert(!calls.slice(before).some((c) => c.model === 'locator'));
    assert.equal(await indexed(source), 0);
    console.log('PASS additional book without index reports missing, no invented source or agent call');
    await index(source);
  }
  await selectSource('Beta');
  const turn = await send('other-in-book', '查另一本书里写到了什么鸟');
  const modelShort = JSON.stringify(calls.at(-1).messages);
  const citation = page.getByTestId('inbook-ai-citation-1').first();
  const actualSource = calls.at(-1).messages.findLast((m) => m.role === 'tool');
  assert(actualSource?.content.includes('Beta evidence'), actualSource?.content);
  await citation.waitFor();
  console.log('Second chapter', turn.chapterTitle, turn.chapterText?.length, turn.chapterText?.slice(0, 20));
  assert.deepEqual(turn.otherBooks, [{ bookKey: source, fileSha256: (await book(source)).fileSha256 }]);
  assert.equal(turn.searchBook, true);
  assert.equal(turn.searchNotes, false);
  assert.equal(turn.otherBookAgent, undefined);
  assert.equal(turn.otherBookTarget, undefined);
  assert.equal(turn.otherBookDefault, undefined);
  assert.equal(turn.semanticModel, undefined);
  assert.equal(turn.bookAgent, '["test","locator"]');
  assert.equal(turn.bookDefault, true);
  assert.equal(turn.bookTarget, JSON.stringify([current.providers[0].baseUrl, 'openai']));
  const picked = calls.at(-2);
  assert.equal(picked.model, 'locator');
  assert(!picked.tools);
  assert(JSON.stringify(picked.messages).includes('Beta evidence'));
  assert(!JSON.stringify(picked.messages).includes('SECOND_ONLY'));
  console.log('PASS separately authorized additional book', encoder ?? 'keyword', 'agent sees only its candidates');
  await delay(1900);
  const before = [await position(main), await position(source)],
    count = writes.length;
  await ai.click();
  await page.keyboard.insertText('草稿保留，');
  assert.equal(await ai.inputValue(), '草稿保留，');
  await citation.click();
  const dialog = page.getByRole('dialog', { name: '出处预览' });
  await dialog.getByText(/山中鸟鸣/).waitFor();
  const open = dialog.getByRole('button', { name: '打开原书核对' });
  await open.waitFor();
  console.log('Cross-book snapshot actions', await dialog.locator('button').allTextContents());
  assert.equal(long.chapterTitle, 'Third');
  assert.equal(turn.chapterTitle, 'Second');
  assert(long.chapterText.startsWith('THIRD_ONLY') && long.chapterText.match(/last/g)?.length === 1700);
  assert(turn.chapterText.startsWith('SECOND_ONLY') && !/FIRST_ONLY|THIRD_ONLY/.test(turn.chapterText));
  assert.equal(turn.chapterText.match(/read here/g)?.length, 320);
  assert(modelLong.includes('THIRD_ONLY') && !/FIRST_ONLY|SECOND_ONLY/.test(modelLong));
  assert(modelShort.includes('SECOND_ONLY') && !/FIRST_ONLY|THIRD_ONLY/.test(modelShort));
  console.log('PASS single XHTML, complete long chapter within the configured budget, short chapter stops before next fragment');
  await open.click();
  const original = dialog.locator('iframe');
  await original.waitFor();
  await wait(() =>
    original.evaluate((frame) =>
      frame.contentWindow.reader?.view?.renderer
        ?.getContents()
        .some((c) => c.doc.body.innerText.includes('Beta evidence')),
    ),
  );
  await delay(1900);
  await snap('inbook-other-source');
  await width(390);
  await snap('inbook-other-narrow');
  const currentCfi = () => original.evaluate((frame) => frame.contentWindow.reader.view.lastLocation.cfi);
  const initialCfi = await currentCfi();
  await dialog.getByRole('button', { name: '下一页' }).click();
  await wait(async () => (await currentCfi()) !== initialCfi);
  await delay(1900);
  await width(1360);
  assert.equal(writes.length, count);
  assert.deepEqual([await position(main), await position(source)], before);
  await dialog.getByRole('button', { name: '关闭', exact: true }).click();
  await dialog.waitFor({ state: 'hidden' });
  assert.equal(decodeURIComponent(new URL(page.url()).pathname), '/read/' + main);
  await delay(1700);
  assert.equal(writes.length, count);
  assert.equal(await ai.inputValue(), '草稿保留，');
  const next = await send('other-expired', '继续聊');
  assert.equal(next.messages.at(-1).content, '草稿保留，继续聊');
  console.log('PASS 390px preview turn and resize preserve the composer draft and allow typing and sending');
  assert.equal(next.otherBooks, undefined);
  assert.equal(next.searchBook, true);
  assert.equal(next.bookAgent, turn.bookAgent);
  assert.equal(next.otherBookAgent, undefined);
  assert.equal(next.otherBookTarget, undefined);
  const go = dialog.getByRole('button', { name: '从这里继续读', exact: true });
  const close = dialog.getByRole('button', { name: '关闭', exact: true });
  const refuse = async (fields, button) => {
    const json = { ...(await book(source)), ...fields };
    const endpoint = (u) => decodeURIComponent(u.pathname) === '/api/books/' + source;
    let reads = 0;
    // Keep serving the changed edition until the check settles. StrictMode
    // starts and abandons the first load before the second effect runs.
    await page.route(endpoint, (route) => {
      reads++;
      return route.fulfill({ json });
    });
    try {
      await button.click();
      await dialog.getByRole('alert').waitFor({ timeout: 8000 });
      assert.equal(await go.count(), 0);
      assert.equal(await dialog.locator('iframe').count(), 0);
      assert.equal(decodeURIComponent(new URL(page.url()).pathname), '/read/' + main);
      await close.click();
    } finally {
      console.log('Edition check', Object.keys(fields), 'reads', reads);
      await page.unroute(endpoint);
    }
  };
  await citation.click();
  await refuse({ fileSha256: '1'.repeat(64) }, open);
  await citation.click();
  await refuse({ bookKey: main }, open);
  await citation.click();
  await open.click();
  await go.waitFor();
  await refuse({ fileSha256: '2'.repeat(64) }, go);
  assert.equal(writes.length, count);
  console.log('PASS mismatched book key and changed SHA before preview or while reading the source blocked');

  if (process.env.CHECK_CITATION_PDF) {
    const pdf = await upload('Gamma', makePdf(), '.pdf');
    await index(pdf);
    const pdfBefore = await position(pdf);
    await selectSource('Gamma');
    const pdfTurn = await send('pdf-in-book', '查原书中的 needle', pdf);
    assert.deepEqual(pdfTurn.otherBooks, [{ bookKey: pdf, fileSha256: (await book(pdf)).fileSha256 }]);
    assert.equal(pdfTurn.bookAgent, turn.bookAgent);
    await page.getByTestId('inbook-ai-citation-1').last().click();
    await dialog.getByText(/needle/).waitFor();
    await open.click();
    await dialog.getByText('第 2 / 2 页').waitFor();
    await dialog.locator('canvas').first().waitFor();
    await go.waitFor();
    await snap('inbook-pdf-source');
    await dialog.getByRole('button', { name: '上一页' }).click();
    await dialog.getByText('第 1 / 2 页').waitFor();
    await delay(1900);
    await close.click();
    assert.equal(await position(pdf), pdfBefore);
    assert.equal(writes.length, count);
    console.log('PASS cross-book PDF page 2 inspected and paged back without changing either book');
  }
  await citation.click();
  await open.click();
  await go.click();
  await page.waitForURL((u) => decodeURIComponent(u.pathname) === '/read/' + source);
  assert.equal(new URL(page.url()).searchParams.get('sha'), (await book(source)).fileSha256);
  await wait(async () => (await position(source))?.startsWith('epubcfi(/6/4'));
  assert.equal(await position(main), before[0]);
  assert(writes.slice(count).every((path) => path === '/api/books/' + source + '/progress'));
  console.log(
    'PASS cross-book live source, dismiss without progress, grant expired, explicitly read B and saved only B',
  );
}

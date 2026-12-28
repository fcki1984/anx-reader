// CHECK_READING_TOOLS=1 node scripts/cloud_browser_assistance.mjs
// Set CHECK_CITATION_PDF=1 as well when local Poppler is available.
import assert from 'node:assert/strict';
import { execFileSync } from 'node:child_process';
import { setTimeout as delay } from 'node:timers/promises';
import { makePdf } from './cloud_browser_pdf_fixture.mjs';
import { makeEpub } from './cloud_browser_epub_fixture.mjs';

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
  let encoder;
  if (process.env.CHECK_ADDITIONAL_INDEX) {
    const status = await read('search/semantic');
    encoder = status.selected;
    assert(encoder && status.models.find((m) => m.key === encoder)?.available);
    await api('POST', 'search/semantic', { action: 'build', model: encoder, bookKey: source }, headers);
    await wait(async () => {
      const state = await read('search/semantic?bookKey=' + encodeURIComponent(source));
      return state.models.find((m) => m.key === encoder)?.readyBooks === 1;
    });
  }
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
    await title('书内 AI 伴读').click();
    await wait(() => ai.isEnabled());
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
  const tools = page.locator('.anx-chat-tools details summary').first();
  async function selectSource(name) {
    await tools.click();
    await page.locator('summary').filter({ hasText: '本轮另选可检索的书' }).click();
    await page.getByLabel('搜索其他书籍').fill(name);
    await page.getByRole('checkbox', { name: '原文', exact: true }).check();
    const model = page.getByLabel('本轮另选书籍的检索', { exact: true });
    assert.equal(await model.inputValue(), '');
    if (name === 'Beta') {
      const hybrid = page.getByRole('checkbox', { name: /同时用云库本机模型检索/ });
      if (encoder) await hybrid.check();
      else assert.equal(await hybrid.isChecked(), false);
      const locator = model.locator('option').filter({ hasText: 'locator' });
      await model.selectOption(await locator.getAttribute('value'));
      await snap('additional-index-choice');
    }
    await tools.click();
  }
  await selectSource('Beta');
  const turn = await send('other-in-book', '查另一本书里写到了什么鸟');
  const modelShort = JSON.stringify(calls.at(-1).messages);
  const citation = page.getByTestId('inbook-ai-citation-1').first();
  await citation.waitFor();
  console.log('Second chapter', turn.chapterTitle, turn.chapterText?.length, turn.chapterText?.slice(0, 20));
  assert.equal(turn.otherBooks[0].bookKey, source);
  assert.equal(turn.otherBooks[0].semanticModel, encoder);
  assert.equal(turn.otherBookAgent, '["test","locator"]');
  assert.equal(turn.bookAgent, undefined);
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
  console.log('Cross-book snapshot actions', await dialog.locator('button').allTextContents());
  assert(long.chapterText.startsWith('THIRD_ONLY') && long.chapterText.length === 6000);
  assert(turn.chapterText.startsWith('SECOND_ONLY') && !/FIRST_ONLY|THIRD_ONLY/.test(turn.chapterText));
  assert(turn.chapterText.length < 6000);
  assert(modelLong.includes('THIRD_ONLY') && !/FIRST_ONLY|SECOND_ONLY/.test(modelLong));
  assert(modelShort.includes('SECOND_ONLY') && !/FIRST_ONLY|THIRD_ONLY/.test(modelShort));
  console.log('PASS single XHTML, long chapter capped at 6000, short chapter stops before next fragment');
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
    const pdfBefore = await position(pdf);
    await selectSource('Gamma');
    const pdfTurn = await send('pdf-in-book', '查原书中的 needle', pdf);
    assert.equal(pdfTurn.otherBooks[0].bookKey, pdf);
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

// REFERENCE_COMIC=1 node scripts/cloud_browser_epub_reference.mjs
// Test the renderer with the same per-page and manifest boundaries as the CBZ API.
import assert from 'node:assert/strict';
import { setTimeout as delay } from 'node:timers/promises';
import { revealReaderToolbar } from './cloud_browser_reader_tools.mjs';

export function fixtures(books) {
  const prefs = new Map();
  for (const [bookKey, title] of [['sea', '海岸图志'], ['ridge', '山行图志']]) {
    const fileSha256 = bookKey + '-v1';
    books.push({ ...books[0], format: 'cbz', filePath: bookKey + '.cbz', fileSha256, bookKey, title,
      lastReadPosition: 'cbz:1:2:8:0', readingPercentage: .25 });
    prefs.set(bookKey, {});
  }
  return (req, path) => {
    const key = path.split('/')[3];
    if (!prefs.has(key)) return;
    if (path === '/api/books/' + key + '/preferences') {
      if (req.method() === 'PATCH') Object.assign(prefs.get(key), req.postDataJSON().patch);
      return { json: { verified: true, conflict: false, revision: 'v1', values: prefs.get(key) } };
    }
    if (path === '/api/comics/' + key + '/manifest')
      return { json: { bookKey: key, pageCount: 8, etag: '"cbz-manifest-' + key + '-v1"' } };
    if (path.startsWith('/api/comics/' + key + '/page/')) {
      assert.equal(req.method(), 'GET');
      const n = Number(path.split('/').at(-1)) + 1;
      const paper = key === 'sea' ? '#1f5365' : '#654420';
      return { contentType: 'image/svg+xml', body: `<svg xmlns="http://www.w3.org/2000/svg" width="600" height="900">
        <rect width="600" height="900" fill="#e8e4d7"/><rect x="26" y="26" width="548" height="848" fill="${paper}"/>
        <circle cx="300" cy="370" r="${100+n*10}" fill="#f3c98d"/><path d="M37 652L194 457L357 578L460 513L563 684V863H37Z" fill="#9bbaa8"/>
        <text x="50" y="96" font-size="35" fill="#ffffff">${key} / ${n}</text></svg>` };
    }
  };
}

export async function check({ page, ready, click, shot, writes, opened, books, origin, width, cfi, makeFreshPage }) {
  const main = page.locator('[data-comic-main]');
  const ref = page.locator('[aria-label="参考阅读"]');
  const dialog = page.getByRole('dialog', { name: '并排阅读' });
  const button = (pane, title) => pane.getByTitle(title, { exact: true });
  const select = async name => {
    await dialog.getByRole('button', { name }).click();
    await dialog.waitFor({ state: 'hidden' });
  };
  const wheel = async (pane, pixels = 100) => {
    const box = await pane.getByTestId('comic-viewport').boundingBox();
    await page.mouse.move(box.x + box.width / 2, box.y + box.height * .6);
    await page.mouse.wheel(0, pixels);
    await delay(350);
  };
  const checkPage = async (pane, n) => {
    await pane.locator('[data-comic-page="' + n + '"] img').first().waitFor({ state: 'visible' });
    await pane.getByLabel('漫画页码进度条').evaluate((el, n) => {
      if (Number(el.value) !== n) throw Error('Expected ' + n + ', actual ' + el.value);
    }, n);
  };
  const mode = async (pane, name) => {
    await button(pane, '漫画阅读设置').click();
    await pane.getByTestId('comic-mode-' + name).click();
    await button(pane, '关闭').click();
  };
  const changed = () => books.find(b => b.bookKey === 'ridge');
  const compare = () => button(main, '并排阅读').click();
  const close = () => button(ref, '结束并排阅读').click();

  await click('并排阅读');
  await select(/海岸图志/);
  await checkPage(ref, 2);
  const originalCfi = await cfi(0);
  await wheel(ref);
  await checkPage(ref, 3);
  await page.keyboard.press('PageDown');
  await checkPage(ref, 4);
  assert.equal(await cfi(0), originalCfi);
  assert(!opened.includes('sea') && writes.every(w => w.book !== 'sea'));
  await shot('epub-comic');
  await close();

  await page.goto(origin + '/read/sea');
  await checkPage(main, 2);
  await compare();
  await select(/对照本书/);
  await checkPage(ref, 4);
  await mode(ref, 'rtl');
  assert.equal(await main.getByLabel('漫画页码进度条').getAttribute('dir'), 'ltr');
  assert.equal(await ref.getByLabel('漫画页码进度条').getAttribute('dir'), 'rtl');
  await page.keyboard.press('ArrowLeft');
  await checkPage(ref, 5);
  await page.keyboard.press('ArrowLeft');
  await checkPage(ref, 6);
  await checkPage(main, 2);
  await button(ref, '缩放').click();
  await button(ref, '放大').click();
  assert.equal(await button(ref, '恢复原始大小').innerText(), '125% · 还原');
  assert.equal(await button(main, '恢复原始大小').count(), 0);
  await button(ref, '恢复原始大小').click();
  await button(ref, '旋转漫画').click();
  await ref.getByText('顺时针旋转 90°').click();
  await button(ref, '关闭').click();
  await checkPage(ref, 6);
  await shot('same-comic');
  assert(!writes.some(w => w.book === 'sea' && w.lastReadPosition !== 'cbz:1:2:8:0'));
  await wheel(main);
  await checkPage(main, 3);
  await page.keyboard.press('ArrowRight');
  await checkPage(main, 4);
  await checkPage(ref, 6);
  await ref.getByText('从这里继续读').click();
  await ref.waitFor({ state: 'hidden' });
  await checkPage(main, 6);
  await delay(1500);
  assert(writes.some(w => w.book === 'sea' && w.lastReadPosition === 'cbz:1:6:8:0'));
  console.log(width, 'PASS EPUB/CBZ and same-edition RTL, wheel, keys, independent zoom, explicit continuation');
  await compare();
  await checkPage(ref, 6);
  await button(ref, '更换参考书').click();
  await select(/山行图志/);
  await checkPage(ref, 2);
  await mode(ref, 'webtoon');
  await wheel(ref, 160);
  const offset = await ref.getByTestId('comic-viewport').evaluate(el => el.scrollTop);
  await shot('comic-strip');
  await button(ref, '放大镜').click();
  const lens = ref.locator('[data-comic-lens]');
  await lens.waitFor();
  assert.equal(await main.locator('[data-comic-lens]').count(), 0);
  assert.match(await lens.locator('img').getAttribute('src'), /ridge.*variant=original.*v=ridge-v1/);
  const art = await ref.getByTestId('comic-viewport').boundingBox();
  await page.mouse.move(art.x + art.width*.2, art.y + art.height*.2);
  await page.mouse.down();
  await page.mouse.move(art.x + art.width*.6, art.y + art.height*.6);
  await page.mouse.up();
  await shot('comic-lens');
  await ref.getByText('查看整张原图').click();
  await ref.locator('[data-comic-original]').waitFor();
  await ref.getByText('返回放大镜').click();
  await button(ref, '关闭放大镜').click();
  await checkPage(main, 6);
  await delay(900);
  assert(!opened.includes('ridge') && writes.every(w => w.book !== 'ridge'));
  const fresh = await makeFreshPage();
  try {
    await fresh.goto(origin + '/read/sea');
    const freshMain = fresh.locator('[data-comic-main]');
    await checkPage(freshMain, 6);
    await button(freshMain, '并排阅读').click();
    const other = fresh.locator('[data-comic-reference]');
    await checkPage(other, 2);
    await delay(700);
    const restored = await other.getByTestId('comic-viewport').evaluate(el => el.scrollTop);
    assert(Math.abs(restored - offset) <= 2 && offset > 160, 'strip restore ' + offset + ' vs ' + restored);
  } finally { await fresh.close(); }
  changed().fileSha256 = 'ridge-v2';
  await ref.getByText('从这里继续读').click();
  await ref.getByText(/参考漫画已删除/).waitFor();
  await checkPage(main, 6);
  await close();
  await compare();
  await dialog.getByText(/参考书已删除/).waitFor();
  changed().fileSha256 = 'ridge-v1';
  await select(/对照译本/);
  await ready(0);
  await revealReaderToolbar(page, 1);
  await click('参考下一页');
  await delay(600);
  await checkPage(main, 6);
  await shot('comic-epub');
  await revealReaderToolbar(page, 1);
  await close();
  console.log(width, 'PASS two CBZs, strip restore in fresh browser, lens, edition re-check and CBZ/EPUB');

  await compare();
  await ready(0);
  await revealReaderToolbar(page, 1);
  await button(ref, '更换参考书').click();
  await select(/引文图册/);
  await ref.locator('[data-pdf-page="1"] canvas').waitFor();
  await button(ref, '参考下一页').click();
  await ref.locator('[data-pdf-page="2"] canvas').waitFor();
  await checkPage(main, 6);
  await shot('comic-pdf');
  assert(!opened.includes('pdf') && writes.every(w => w.book !== 'pdf'));
  await ref.getByText('从这里继续读').click();
  const pdf = page.locator('.anx-pdf-book');
  await pdf.locator('[data-pdf-page="2"] canvas').waitFor();
  await revealReaderToolbar(page);
  if (!await button(pdf, '并排阅读').isVisible()) await click('更多阅读操作');
  await click('并排阅读');
  await select(/海岸图志/);
  await checkPage(ref, 6);
  await wheel(ref);
  await checkPage(ref, 7);
  await page.keyboard.press('PageDown');
  await checkPage(ref, 8);
  assert(await pdf.locator('[data-pdf-page="2"] canvas').isVisible());
  await shot('pdf-comic');
  await ref.getByText('从这里继续读').click();
  await checkPage(main, 8);
  await delay(1500);
  assert(writes.some(w => w.book === 'sea' && w.lastReadPosition === 'cbz:1:8:8:0'));
  assert(!opened.includes('ridge') && writes.every(w => !['ridge','other'].includes(w.book)));
  console.log(width, 'PASS CBZ/PDF, PDF/CBZ, final validated continuation');
}

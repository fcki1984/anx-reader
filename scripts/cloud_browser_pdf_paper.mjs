// PDF_PAPER=1 ENGINE=chromium|webkit node scripts/cloud_browser_reading_preferences.mjs
// Import a real synthetic PDF and compare its white, black and red samples
// before and after the compositor. The original bitmap must not be changed.
import assert from 'node:assert/strict';
import { join } from 'node:path';
import { makePdf } from './cloud_browser_pdf_fixture.mjs';
import { revealReaderToolbar } from './cloud_browser_reader_tools.mjs';

export async function checkPdfPaper({ page, url, out, submit }) {
  const appearance = edits => submit('preferences/appearance', JSON.stringify(edits), 'PATCH');
  const files = [];
  page.on('request', request => {
    const path = new URL(request.url()).pathname;
    if (path.includes('/reader-paper/') || path.includes('/api/assets/bgimg/')) files.push(path);
  });
  const pdf = makePdf({ colorSamples: true });
  const book = await submit('books/import', pdf, 'POST', {
    'content-type': 'application/pdf', 'x-filename': 'sample.pdf', 'x-anx-file-size': String(pdf.length),
  });
  assert(book.bookKey);
  await appearance({ themeColor: 0xff4055a1, themeMode: 'light', trueDarkMode: false, eInkMode: false });
  await submit('preferences/reading', JSON.stringify({ followReadingAppearance: true }), 'PATCH');
  await submit('preferences/comicPdf', JSON.stringify({ pdfConfig: JSON.stringify({ colorMode: 'followTheme' }) }), 'PATCH');
  await page.setViewportSize({ width: 1440, height: 900 });
  await page.emulateMedia({ colorScheme: 'dark', reducedMotion: 'reduce' });
  await page.goto(url + '/read/' + encodeURIComponent(book.bookKey));
  const canvas = page.locator('[data-pdf-page="1"] canvas');
  await canvas.waitFor();
  await revealReaderToolbar(page);
  await page.getByTitle('适页', { exact: true }).click();
  await page.waitForFunction(() => {
    const canvas = document.querySelector('[data-pdf-page="1"] canvas');
    if (!canvas || canvas.height > window.innerHeight || canvas.height < 500) return false;
    const pixel = canvas.getContext('2d').getImageData(canvas.width / 2, canvas.height * 490 / 740, 1, 1).data;
    return pixel[0] === 255 && !pixel[1] && !pixel[2];
  });
  const samples = async (label, paper, ink, original = false) => {
    const rgb = hex => hex.slice(1).match(/../g).map(s => parseInt(s, 16));
    await page.waitForFunction(({ paper, ink, original }) => {
      const root = getComputedStyle(document.documentElement);
      const get = name => root.getPropertyValue('--anx-' + name).trim().toUpperCase();
      const sheet = document.querySelector('.anx-pdf');
      return get('paper') === paper && get('ink') === ink &&
        (original || sheet?.dataset.readerPaper?.toUpperCase() === paper);
    }, { paper, ink, original });
    await revealReaderToolbar(page);
    const colors = await page.evaluate(() => {
      const root = getComputedStyle(document.documentElement);
      const color = key => 'rgb(' + root.getPropertyValue('--anx-' + key).trim().slice(1)
        .match(/../g).map(s => parseInt(s, 16)).join(', ') + ')';
      const bar = getComputedStyle(document.querySelector('.anx-pdf-toolbar'));
      const sheet = getComputedStyle(document.querySelector('.anx-pdf-viewport'));
      return {
        menu: bar.backgroundColor === color('surface-container') && bar.color === color('on-surface'),
        paper: sheet.backgroundColor === color('paper'), ink: sheet.color === color('ink'),
        texture: sheet.backgroundImage !== 'none',
      };
    });
    assert.equal(colors.menu, true);
    assert.equal(colors.texture, false);
    if (!original) assert(colors.paper && colors.ink);
    await page.screenshot({ path: join(out, label + '.png') });
    const pixels = await canvas.screenshot();
    const [raw, shown] = await canvas.evaluate(async (source, png) => {
      const image = new Image();
      image.src = 'data:image/png;base64,' + png;
      await image.decode();
      const clipped = document.createElement('canvas');
      clipped.width = image.width;
      clipped.height = image.height;
      clipped.getContext('2d').drawImage(image, 0, 0);
      return [source, clipped].map(el => [250, 370, 490].map(y =>
        [...el.getContext('2d').getImageData(el.width / 2, el.height * y / 740, 1, 1).data].slice(0, 3)));
    }, pixels.toString('base64'));
    assert.deepEqual(raw, [[255, 255, 255], [0, 0, 0], [255, 0, 0]]);
    assert.deepEqual(shown, original ? raw : [rgb(paper), rgb(ink), raw[2]]);
    assert.deepEqual(files, []);
    console.log('PASS', label, JSON.stringify({ raw, shown, colors, files }));
  };
  await samples('pdf-app-light', '#EFF2FB', '#273957');
  await appearance({ themeMode: 'system' });
  await samples('pdf-system-dark', '#151E30', '#DCE6FC');
  await appearance({ trueDarkMode: true });
  await samples('pdf-true-black', '#000000', '#DCE6FC');
  await appearance({ eInkMode: true });
  await samples('pdf-eink', '#FFFFFF', '#000000');
  await appearance({ eInkMode: false, trueDarkMode: false, themeColor: 0xff934330 });
  await samples('pdf-palette', '#2B1C19', '#F4DDD3');
  await revealReaderToolbar(page);
  await page.getByTitle('阅读设置', { exact: true }).click();
  await page.locator('[data-pdf-tool="filter"]').selectOption('normal');
  await page.getByRole('button', { name: '关闭 PDF 面板' }).click();
  await samples('pdf-original', '#2B1C19', '#F4DDD3', true);
}

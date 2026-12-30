// EPUB_PAPER=1 ENGINE=chromium|webkit node scripts/cloud_browser_reading_preferences.mjs
// Three empty browser profiles log into the same disposable library. Exercise
// the actual Foliate pages, including their paper layer, rather than a palette sample.
import assert from 'node:assert/strict';
import { join } from 'node:path';
import { setTimeout as delay } from 'node:timers/promises';

export async function checkPaper({ page, login, book, values, writes, images, out, submit }) {
  const appearance = (edits) => submit('preferences/appearance', JSON.stringify(edits), 'PATCH');
  await appearance({ themeColor: 0xff4055a1, themeMode: 'system', trueDarkMode: false, eInkMode: false });
  const image = { ...JSON.parse(values.bgimg), opacity: 1 };
  await submit('preferences/reading', JSON.stringify({
    readTheme: JSON.stringify({ paper: 'app', backgroundColor: 'FFEFF2FB', textColor: 'FF273957' }),
    bgimg: JSON.stringify(image), autoAdjustReadingTheme: true,
    readStyle: JSON.stringify({ ...JSON.parse(values.readStyle), maxColumnCount: 0 }),
    font: JSON.stringify({ name: 'system', label: 'system', path: 'system' }),
  }), 'PATCH');
  const imageLoaded = async name => {
    // Setting the renderer attribute can precede WebKit's actual request.
    for (let i = 0; i < 80; i++) {
      if (images.some(([path, code]) => path.endsWith(name) && code === 200)) return;
      await delay(100);
    }
    assert.fail('No successful background response for ' + name + ': ' + JSON.stringify(images));
  };
  const read = () => page.evaluate(async () => {
    const { requestJson } = await import('/src/api/client.ts');
    return (await requestJson('/api/preferences/values/reading')).values;
  });
  const open = async (scheme, width) => {
    await page.setViewportSize({ width, height: 900 });
    await page.emulateMedia({ colorScheme: scheme, reducedMotion: 'reduce' });
    await page.goto(book);
    await page.waitForFunction(() => document.querySelector('iframe')?.contentWindow.reader?.view?.lastLocation?.cfi);
    const handle = page.locator('[data-epub-main] .reader-toolbar-handle');
    if (await handle.getAttribute('aria-pressed') !== 'true') await handle.click();
  };
  const button = name => page.getByRole('button', { name, exact: true });
  const title = title => page.getByTitle(title, { exact: true });
  const choose = page => page.getByLabel('纸张背景', { exact: true });
  const change = async action => {
    const saved = page.waitForResponse(r => r.url().endsWith('/api/preferences/reading') &&
      r.request().method() === 'PATCH');
    await action();
    assert.equal((await saved).status(), 200);
  };
  const shot = name => page.screenshot({ path: join(out, name + '.png') });
  const state = () => page.evaluate(() => {
    const root = getComputedStyle(document.documentElement);
    const get = name => root.getPropertyValue('--anx-' + name).trim().toUpperCase();
    const rgb = hex => hex && 'rgb(' + hex.slice(1).match(/../g).map(s => parseInt(s, 16)).join(', ') + ')';
    const reader = document.querySelector('[data-reader-paper]');
    const bar = document.querySelector('.anx-reader-header');
    const side = document.querySelector('[title="更换参考书"]')?.parentElement;
    const menuColors = bar => bar && getComputedStyle(bar).backgroundColor === rgb(get('surface-container')) &&
      getComputedStyle(bar).color === rgb(get('on-surface'));
    return {
      app: get('paper'), ink: get('ink'), panel: get('surface-container'), text: get('on-surface'),
      paper: reader?.dataset.readerPaper?.toUpperCase(),
      bg: reader && getComputedStyle(reader).backgroundColor,
      fg: reader && getComputedStyle(reader).color,
      menu: menuColors(bar), sideMenu: menuColors(side),
      frames: Array.from(document.querySelectorAll('iframe'), frame => {
        const view = frame.contentWindow.reader?.view;
        const r = view?.renderer;
        const top = r?.shadowRoot?.getElementById('top');
        const cover = r?.shadowRoot?.getElementById('background');
        const doc = r?.getContents()?.[0]?.doc;
        const para = doc?.querySelector('p');
        return {
          bg: r?.getAttribute('background-color')?.toUpperCase(),
          surface: top && getComputedStyle(top).backgroundColor,
          spread: top?.classList.contains('spread'), columns: r?.heads?.length,
          gutter: top && getComputedStyle(top, '::after').backgroundImage.startsWith('linear-gradient'),
          texture: r?.getAttribute('bgimg-url')?.split('?')[0].split('/').pop(),
          image: cover && getComputedStyle(cover).backgroundImage !== 'none',
          ink: para && doc.defaultView.getComputedStyle(para).color,
          position: view?.lastLocation?.cfi, original: !!frame.contentWindow.__paperVisit,
        };
      }),
    };
  });
  const rgb = hex => 'rgb(' + hex.slice(1).match(/../g).map(s => parseInt(s, 16)).join(', ') + ')';
  const check = async (label, { app, paper, ink, texture = 'none', count = 1, spread, original = false }) => {
    let last;
    for (let i = 0; i < 100; i++) {
      last = await state();
      const bg = paper || last.app;
      const fg = ink || last.ink;
      if ((!app || last.app === app) && last.paper === bg && last.bg === rgb(bg) && last.fg === rgb(fg) &&
          last.frames.length === count && last.frames.every(frame => frame.bg === bg &&
            frame.surface === rgb(bg) && frame.ink === rgb(fg) && frame.texture === texture &&
            frame.image === (texture !== 'none') && frame.position && (!original || frame.original) &&
            (spread === undefined || (frame.spread === spread && frame.gutter === spread)))) {
        console.log('PASS', label, JSON.stringify(last));
        return last;
      }
      await delay(100);
    }
    throw Error(label + ' ' + JSON.stringify(last));
  };
  await open('light', 1920);
  const old = await check('legacy uploaded image', { app: '#EFF2FB', texture: 'bg1.jpg', spread: true });
  assert.equal(old.menu, true);
  assert.deepEqual(writes, []);
  await imageLoaded('bg1.jpg');
  await shot('legacy-upload');
  await title('排版与主题').click();
  await change(() => button('跟随主题').click());
  await check('explicit theme removes the opaque image and paints the spread', { app: '#EFF2FB', spread: true });
  assert.equal(await choose(page).inputValue(), '');
  assert.deepEqual(JSON.parse((await read()).bgimg), { ...image, enabled: false });
  await button('关闭排版').click();
  await shot('light-spread');
  await title('并排阅读').click();
  await page.getByRole('button', { name: /对照本书/ }).click();
  await check('paired light', { app: '#EFF2FB', count: 2, spread: false });
  const second = page.locator('[aria-label="参考阅读"] .reader-toolbar-handle');
  if (await second.getAttribute('aria-pressed') !== 'true') await second.click();
  await page.evaluate(() => document.querySelectorAll('iframe').forEach(frame => { frame.contentWindow.__paperVisit = true; }));
  const pair = { count: 2, spread: false, original: true };
  const positions = (await state()).frames.map(f => f.position);
  await page.emulateMedia({ colorScheme: 'dark' });
  await check('paired system night', { ...pair, app: '#151E30' });
  await appearance({ trueDarkMode: true });
  const black = await check('paired true dark', { ...pair, app: '#000000' });
  assert.equal(black.menu, true);
  assert.equal(black.sideMenu, true);
  await shot('paired-black');
  await appearance({ themeColor: 0xff214265 });
  await page.waitForFunction(() => getComputedStyle(document.documentElement).getPropertyValue('--anx-ink').trim().toLowerCase() === '#e1e2e8');
  await check('custom seed in true dark', { ...pair, app: '#000000' });
  await appearance({ eInkMode: true });
  const mono = await check('paired e-ink', { ...pair, app: '#FFFFFF', ink: '#000000' });
  assert.equal(mono.menu, true);
  assert.equal(mono.sideMenu, true);
  await shot('paired-eink');
  await appearance({ eInkMode: false, trueDarkMode: false, themeColor: 0xff934330 });
  await check('paired palette change', { ...pair, app: '#2B1C19' });
  assert.deepEqual((await state()).frames.map(f => f.position), positions);
  assert.equal(writes.length, 1, 'no save on system or app style changes');
  await title('排版与主题').click();
  await change(() => button('护眼米黄').click());
  const fixed = { paper: '#F5ECD7', ink: '#433422' };
  await check('paired fixed color', { ...pair, ...fixed });
  await page.emulateMedia({ colorScheme: 'light' });
  await check('fixed remains through day', { ...pair, ...fixed, app: '#FAEEE5' });
  await shot('paired-fixed');
  await page.context().close();

  page = await login();
  await open('dark', 390);
  await check('fresh mobile profile restores fixed color', { ...fixed, app: '#2B1C19' });
  await title('排版与主题').click();
  await change(() => button('恢复上次背景').click());
  await check('restore previous night upload', { ...fixed, texture: 'bg2.jpg' });
  assert.deepEqual(JSON.parse((await read()).bgimg), { ...image, enabled: true });
  assert.equal(await choose(page).evaluate(el => el.selectedOptions[0].textContent), '夜间 bg2.jpg · 日间 bg1.jpg');
  await imageLoaded('bg2.jpg');
  await shot('night-upload');
  await change(() => button('纯黑').click());
  await check('fixed black removes texture', { paper: '#000000', ink: '#FEFFEB' });
  await change(() => button('跟随主题').click());
  await change(() => choose(page).selectOption('assets:paper_amber.jpg'));
  await check('explicit amber night texture', { app: '#2B1C19', texture: 'paper_amber_night.jpg' });
  await page.emulateMedia({ colorScheme: 'light' });
  await check('explicit amber day texture', { app: '#FAEEE5', texture: 'paper_amber.jpg' });
  await change(() => button('跟随主题').click());
  await check('switch back to plain paper', { app: '#FAEEE5' });
  await shot('mobile-plain');
  await page.setViewportSize({ width: 320, height: 680 });
  for (const control of [button('跟随主题'), button('纯黑'), choose(page), title('上传背景'), button('恢复上次背景')]) {
    const rect = await control.boundingBox();
    assert(rect && rect.x >= 0 && rect.x + rect.width <= 320 && rect.y >= 0 && rect.y + rect.height <= 680,
      'Paper control outside the narrow viewport: ' + control + ' ' + JSON.stringify(rect));
  }
  await shot('narrow-plain');
  await page.context().close();
  page = await login();
  await open('dark', 1920);
  await check('new desktop follows theme with texture off', { app: '#2B1C19', spread: true });
  await title('排版与主题').click();
  await change(() => button('恢复上次背景').click());
  await check('new desktop can restore remembered amber night texture', { app: '#2B1C19', texture: 'paper_amber_night.jpg' });
  await page.context().close();
}

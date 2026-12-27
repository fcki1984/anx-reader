// Disposable browser profiles + intercepted API. No library, account or model required.
import assert from 'node:assert/strict';
import { readFileSync } from 'node:fs';
import { makeEpub } from './cloud_browser_epub_fixture.mjs';
import { resolve } from 'node:path';
import { setTimeout as delay } from 'node:timers/promises';
import { createServer } from '../web_client/node_modules/vite/dist/node/index.js';

const playwright = await import(process.env.PLAYWRIGHT || 'playwright-core');
const { chromium, webkit } = playwright.default ?? playwright;
const bundle = process.env.CHECK_BUNDLE
  ? readFileSync(resolve('assets/foliate-js/dist/bundle.js'))
  : null;
let servedBundle = 0;
const book = {
  title: 'Progress',
  bookKey: 'test',
  format: 'epub',
  fileSha256: 'edition',
  filePath: 'test.epub',
  progressHlc: 'test-hlc',
  hasFile: true,
  lastReadPosition: '',
  readingPercentage: 0,
  progressUpdateTimeIso: new Date(0).toISOString(),
};
const writes = [],
  errors = [];
const dev = await createServer({
  root: resolve('web_client'),
  server: { host: '127.0.0.1', port: 0, hmr: false },
  logLevel: 'error',
});
let browser;
try {
  await dev.listen();
  const url = 'http://127.0.0.1:' + dev.httpServer.address().port + '/read/test';
  browser = process.env.WEBKIT ? await webkit.launch({executablePath:process.env.WEBKIT}) : await chromium.launch({
    executablePath: process.env.CHROME,
    args: ['--disable-gpu', '--no-sandbox'],
  });
  console.log(process.env.WEBKIT ? 'WebKit' : 'Chromium',browser.version());
  let epub;
  async function open(id, width, height) {
    const page = await browser.newPage({ viewport: { width, height }, reducedMotion: 'reduce' });
    page.setDefaultTimeout(30000);
    await page.addInitScript(()=>{ window.loaded = false; window.addEventListener('message',e=>{ if(e.data?.name==='onLoadEnd') window.loaded=e.data.data??{}; }); });
    page.on('pageerror', (e) => {
      errors.push(e.message);
      console.error(e.message);
    });
    await page.addInitScript(() => {
      window.EventSource = class extends EventTarget {
        constructor() {
          super();
          window.source = this;
        }
        close() {}
      };
    });
    await page.route('**/*', (route) => {
      const req = route.request(),
        { origin, pathname } = new URL(req.url());
      if (origin !== new URL(url).origin) return route.abort();
      if (bundle && pathname === '/foliate-js/src/book.js') {
        servedBundle++;
        return route.fulfill({ contentType: 'text/javascript', body: bundle });
      }
      if (!pathname.startsWith('/api/')) return route.continue();
      if (pathname.endsWith('/test.epub'))
        return route.fulfill({ contentType: 'application/epub+zip', body: epub });
      if (pathname === '/api/auth/me')
        return route.fulfill({ json: { deviceId: id, libraryId: 'demo', generation: '1' } });
      if (pathname === '/api/books/test') return route.fulfill({ json: book });
      if (pathname.endsWith('/progress') || pathname.endsWith('/reading-time')) {
        const data = req.postDataJSON();
        writes.push({ id, ...data });
        console.log(id, data);
        if (data.lastReadPosition) {
          Object.assign(book, data, { progressUpdateTimeIso: data.readAt });
          return route.fulfill({ json: book });
        }
      }
      return route.fulfill({
        json: {
          payload: {},
          values: {},
          conflicts: [],
          items: [],
          notes: [],
          themes: [],
          groups: [],
          tags: [],
          books: [],
        },
      });
    });
    await page.goto(url);
    await page.waitForFunction(()=>window.loaded);
    return page;
  }
  const variants = [
    ['simple', '<div><img src="square.svg" /></div>', 'epubcfi(/6/2!/4/2,,/2)'],
    ['nested', '<div><div><img src="square.svg" /></div></div>', 'epubcfi(/6/2!/4/2,,/2/2)'],
    ['leading break', '<span></span><div><img src="square.svg" /></div>', 'epubcfi(/6/2!/4,/2,/4/2)'],
    ['prefix', '<div></div><div><span><img src="square.svg" /></span></div>', 'epubcfi(/6/2!/4,/2,/4/2/2)'],
  ];
  let failures = 0;
  for (const [label, html, cfi] of variants) {
    epub = makeEpub('Test', html);
    book.lastReadPosition = cfi;
    const start = writes.filter(row=>row.lastReadPosition).length;
    const p = await open('A',390,800);
    await delay(400);
    const cover = () => p.evaluate((cfi)=>{
      const w = document.querySelector('iframe').contentWindow;
      const view = w.reader.view;
      const doc = view.renderer.getContents()[0]?.doc;
      const image = doc?.querySelector('img');
      const anchor = doc && view.resolveNavigation(cfi)?.anchor(doc);
      const rect = image?.getBoundingClientRect();
      return {cfi:view.lastLocation?.cfi, loaded:window.loaded, page:view.renderer.page,
        rects:anchor?.getClientRects().length, decoded: !!image?.naturalWidth, width:rect?.width, visible: rect?.right>0 && rect?.height>0, ready:doc?.readyState};
    },cfi);
    const result = await cover();
    console.log(label,result);
    if(!result.cfi || result.page!==1 || !result.decoded || !result.visible || !result.loaded.initialTarget?.resolved) failures++;
    else {
      await p.reload();
      await p.waitForFunction(()=>window.loaded);
      assert((await cover()).cfi);
      assert.equal(writes.filter(row=>row.lastReadPosition).length, start,'restoring an image must not write progress');
      await p.getByTitle('下一页 (→)').click();
      await p.waitForFunction(()=>document.querySelector('iframe')?.contentWindow.reader?.view?.lastLocation?.cfi?.includes('/6/4!'));
      for (let i=0; i<80 && !book.lastReadPosition.includes('/6/4!'); i++) await delay(100);
      assert(book.lastReadPosition.includes('/6/4!'));
    }
    await p.close();
  }
  if (bundle) {
    assert.ok(servedBundle >= 4);
    console.log('Compat bundle served', servedBundle);
  }
  assert.equal(failures,0);
  assert.deepEqual(errors,[]);
  console.log('PASS image-only chapters reopen, emit location, turn, preserve progress until navigation');
} finally {
  await browser?.close();
  await dev.close();
}

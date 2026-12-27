// Synthetic, single-spine Chinese EPUB. No account, external server or build required.
import assert from 'node:assert/strict';
import { execFileSync } from 'node:child_process';
import { resolve } from 'node:path';
import { setTimeout as delay } from 'node:timers/promises';
import { createServer } from '../web_client/node_modules/vite/dist/node/index.js';

const playwright = await import(process.env.PLAYWRIGHT || 'playwright-core');
const { chromium, webkit } = playwright.default ?? playwright;
const host = '127.0.0.1';
const fixture = (sample) =>
  execFileSync(
    'python3',
    [
      '-c',
      `
import zipfile,io,sys
buf=io.BytesIO()
kind=sys.argv[1]
n={'long':1,'many':9516,'dense':9539,'lines':260,'few':100}[kind]
total=670492
phrase='岸边的小船缓缓驶过，远处的青山笼罩在云雾中。'
text=(phrase*(total//len(phrase)+1))[:total-5]+'这是末段。'
with zipfile.ZipFile(buf,'w',compression=zipfile.ZIP_DEFLATED) as z:
 z.writestr('mimetype','application/epub+zip')
 z.writestr('META-INF/container.xml','<container version="1.0" xmlns="urn:oasis:names:tc:opendocument:xmlns:container"><rootfiles><rootfile full-path="content.opf" media-type="application/oebps-package+xml"/></rootfiles></container>')
 z.writestr('content.opf','<package xmlns="http://www.idpf.org/2007/opf" version="3.0" unique-identifier="id"><metadata xmlns:dc="http://purl.org/dc/elements/1.1/"><dc:title>Large chapter</dc:title><dc:identifier id="id">demo</dc:identifier><dc:language>zh</dc:language></metadata><manifest><item id="a" href="a.xhtml" media-type="application/xhtml+xml"/></manifest><spine><itemref idref="a"/></spine></package>')
 start='<html xmlns="http://www.w3.org/1999/xhtml"><head><title>Test</title></head><body>'
 body=''.join('  <p>'+text[i*total//n:(i+1)*total//n]+'</p>\\n' for i in range(n))
 if kind=='dense':
  # Match the structure of a flat 2 MiB chapter, with mixed text and entities.
  body='<br/>\\n<br/>\\n'.join('&#160;'*(3+(i<4995))+f'{i:04d}'+text[i*61:i*61+61-(i<7188)]+'。' for i in range(n))
 elif kind in ('lines','few'):
  body='<br/>\\n<br/>\\n'.join(f'第{i}句。' for i in range(n))
 print('generated XHTML bytes',len((start+body+'</body></html>').encode()),file=sys.stderr)
 z.writestr('a.xhtml',start+body+'</body></html>')
sys.stdout.buffer.write(buf.getvalue())
`,
      sample,
    ],
    { stdio: ['ignore', 'pipe', 'inherit'] },
  );
const dev = await createServer({
  root: resolve('web_client'),
  logLevel: 'error',
  server: { host, port: 0, hmr: false },
});
let browser;
try {
  await dev.listen();
  const base = 'http://' + host + ':' + dev.httpServer.address().port;
  browser = process.env.WEBKIT
    ? await webkit.launch({ executablePath: process.env.WEBKIT })
    : await chromium.launch({ executablePath: process.env.CHROME, args: ['--disable-gpu', '--no-sandbox'] });
  console.log(browser.browserType().name(), browser.version());
  for (const sample of process.argv.length > 2
    ? process.argv.slice(2)
    : ['dense', 'lines', 'few', 'many', 'long']) {
    const file = fixture(sample);
    const page = await browser.newPage({ viewport: { width: 1430, height: 940 }, locale: 'zh-CN' });
    await page.route('**/*', (route) => {
      const u = new URL(route.request().url());
      if (u.origin !== base) return route.abort();
      if (u.pathname === '/sample.epub')
        return route.fulfill({ body: file, contentType: 'application/epub+zip' });
      if (u.pathname === '/test')
        return route.fulfill({ body: '<!doctype html><body style="margin:0">', contentType: 'text/html' });
      return route.continue();
    });
    const start = Date.now();
    const errors = [];
    page.on('pageerror', (e) => errors.push(e.message));
    await page.goto(base + '/test');
    await page.evaluate(async (mode) => {
      const { buildReaderFrameUrl, toFoliateStylePayload, DEFAULT_READER_STYLE } =
        await import('/src/reader/readerStyle.ts');
      const { FoliateBridge } = await import('/src/reader/foliateBridge.ts');
      const stylePayload = toFoliateStylePayload(
        { ...DEFAULT_READER_STYLE, pageTurnStyle: mode },
        { paper: '#fff', ink: '#000', reduceMotion: true },
      );
      const frame = document.createElement('iframe');
      frame.style.cssText = 'width:100vw;height:100vh;border:0';
      window.bridge = new FoliateBridge(() => frame.contentWindow, 'test', {
        onReplaceChapterText() {
          return [];
        },
        onLoadEnd() {
          window.ready = true;
        },
        onRelocated(data) {
          window.locationCFI = data.cfi;
        },
        onFrameError(data) {
          window.frameError = data.message;
        },
      });
      frame.src = buildReaderFrameUrl({
        bookUrl: '/sample.epub',
        initialCfi: '',
        frameToken: 'test',
        stylePayload,
      });
      document.body.append(frame);
    }, 'curl');
    // A renderer stuck in native paint cannot run a page-side timeout.
    const ready = await Promise.race([
      page.waitForFunction(() => window.ready || window.frameError).then(() => true),
      delay(20000, false, { ref: false }),
    ]);
    assert(ready, sample + ' first frame timed out');
    const loadMs = Date.now() - start;
    const result = await page.evaluate(async (sample) => {
      const check = (v, m) => {
        if (!v) throw Error(m);
      };
      check(!window.frameError, window.frameError);
      const v = frames[0].reader.view,
        r = v.renderer,
        d = r.getContents()[0].doc;
      const source = await v.book.sections[0].createDocument();
      const markers = Array.from(d.querySelectorAll('[data-anx-layout-break]'));
      const breaks = d.querySelectorAll('br').length;
      const visible = v.lastLocation.range.toString().length;
      check(
        v.book.sections.length === 1 && d.body.textContent === source.body.textContent,
        'source text changed',
      );
      check(r.pages > 2 && window.locationCFI && visible > 0 && visible < 5000, 'incorrect first spread');
      check(breaks === source.querySelectorAll('br').length, 'missing line breaks');
      check(
        markers.length === Math.max(0, breaks >= 512 ? Math.floor((breaks - 1) / 128) : 0),
        'unexpected marker count',
      );
      check(
        markers.every((m) => !m.textContent && !m.getBoundingClientRect().height),
        'marker affected height',
      );
      const info = { pages: r.pages - 2, breaks, markers: markers.length, visible, cfi: window.locationCFI };
      if (sample === 'dense' || sample === 'lines') {
        const texts = (doc) =>
          Array.from(doc.body.childNodes).filter((x) => x.nodeType === 3 && x.data.trim());
        const live = texts(d),
          raw = texts(source);
        const point = (node) => {
          const range = node.ownerDocument.createRange();
          range.setStart(node, node.data.search(/\S/));
          range.collapse(true);
          return range;
        };
        const samples = [63, 64, 65, 127, 128, Math.floor(live.length / 2), live.length - 1];
        for (const i of samples) {
          const cfi = v.getCFI(0, point(raw[i]));
          const resolved = v.resolveCFI(cfi).anchor(d);
          check(
            cfi === v.getCFI(0, point(live[i])) &&
              resolved.startContainer === live[i] &&
              resolved.startOffset === point(raw[i]).startOffset,
            'old CFI changed at ' + i,
          );
        }
        if (sample === 'lines') {
          const { TTS } = await import('/foliate-js/src/tts.js');
          const speech = new TTS(d);
          for (let i = 0; i < live.length; i++)
            check(
              (i ? speech.next() : speech.start()).trim() === live[i].data.trim(),
              'narration dropped or repeated text at ' + i,
            );
          const positions = () =>
            live.map((node) => {
              const rect = point(node).getBoundingClientRect();
              return [rect.left, rect.top];
            });
          const before = positions();
          markers.forEach((m) => m.remove());
          check(
            JSON.stringify(positions()) === JSON.stringify(before),
            'adjacent characters or blank lines shifted',
          );
        } else {
          const previous = v.lastLocation.cfi;
          await v.next();
          check(r.page === 2 && v.lastLocation.cfi !== previous, 'page did not advance');
          for (const i of [Math.floor(live.length / 2), live.length - 1]) {
            await v.goTo(v.getCFI(0, point(raw[i])));
            check(v.lastLocation.range.intersectsNode(live[i]), 'restored page lacks target at ' + i);
          }
          check(r.page === r.pages - 2, 'chapter end not reachable');
        }
      }
      return info;
    }, sample);
    assert.deepEqual(errors, []);
    console.log('PASS', sample, { loadMs, ...result });
    await page.close();
  }
} finally {
  await browser?.close();
  await dev.close();
}

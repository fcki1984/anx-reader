// Shared synthetic books and read-only browser probes for WebKit and Safari.
import { execFileSync } from 'node:child_process';
import { setTimeout as delay } from 'node:timers/promises';
import { makeEpub } from './cloud_browser_epub_fixture.mjs';

export const crossing = () =>
  makeEpub('渡口潮声。夕阳映着木船，船头站着一只白鹭。海风吹过，远处的灯塔亮了。');

// In sandboxed chapters the Playwright Chromium drag-and-drop detector
// waits for a script callback that cannot run. Drive an actual mouse
// selection without changing the document or relaxing its sandbox.
export async function dragChapter(page, left, right, y) {
  if (page.context().browser().browserType().name() !== 'chromium') {
    await page.mouse.move(left, y);
    await page.mouse.down();
    await page.mouse.move(right, y, { steps: 10 });
    await page.mouse.up();
    return;
  }
  const session = await page.context().newCDPSession(page);
  const mouse = (type, x, buttons) => session.send('Input.dispatchMouseEvent', {
    type, x, y, button: 'left', buttons, clickCount: type === 'mouseMoved' ? 0 : 1,
  });
  try {
    await mouse('mouseMoved', left, 0);
    await mouse('mousePressed', left, 1);
    for (let i = 1; i <= 10; i++) await mouse('mouseMoved', left + (right - left) * i / 10, 1);
    await mouse('mouseReleased', right, 0);
  } finally {
    await session.detach();
  }
}

export async function until(label, check, ms = 25000) {
  const end = Date.now() + ms;
  do {
    const value = await check();
    if (value) return value;
    await delay(200);
  } while (Date.now() < end);
  throw Error('Timed out waiting for ' + label);
}

// Two distinct PNGs, generated in memory without system fonts or image tools.
export function comic() {
  return execFileSync('python3', [
    '-c',
    `
import io, struct, sys, zipfile, zlib
def chunk(tag, data):
    return struct.pack('>I',len(data))+tag+data+struct.pack('>I',zlib.crc32(tag+data))
buf=io.BytesIO()
with zipfile.ZipFile(buf,'w') as archive:
    for i, width in enumerate((320, 400), 1):
        header=struct.pack('>IIBBBBB',width,480,8,2,0,0,0)
        rows=b''.join(b'\\0'+bytes((80*i, y//2, 200)) * width for y in range(480))
        png=b'\\x89PNG\\r\\n\\x1a\\n'+chunk(b'IHDR',header)+chunk(b'IDAT',zlib.compress(rows))+chunk(b'IEND',b'')
        archive.writestr(str(i)+'.png',png)
sys.stdout.buffer.write(buf.getvalue())
`,
  ]);
}

export function readingLocation() {
  const view = document.querySelector('iframe')?.contentWindow.reader?.view;
  if (view?.renderer?.getContents().some((c) => c.doc.body.innerText.includes('渡口潮声')))
    return view.lastLocation?.cfi;
}

export async function passage() {
  const frame = document.querySelector('iframe');
  const view = frame.contentWindow.reader.view;
  const { doc, index } = view.renderer.getContents()[0];
  await doc.fonts.ready;
  const text = doc.querySelector('p').firstChild;
  const start = text.data.indexOf('渡口潮声');
  const range = doc.createRange();
  range.setStart(text, start);
  range.setEnd(text, start + 4);
  const rect = range.getBoundingClientRect();
  const chapter = doc.defaultView.frameElement.getBoundingClientRect();
  const outer = frame.getBoundingClientRect();
  const x = outer.left + chapter.left;
  const y = Math.round(outer.top + chapter.top + rect.top + rect.height / 2);
  // Keep both ends just inside their glyphs, away from caret boundaries.
  const left = Math.round(x + rect.left + 2);
  const right = Math.round(x + rect.right - 2);
  if (right > left && document.elementFromPoint(left, y) === frame)
    return { left, right, y, cfi: view.getCFI(index, range) };
}

export function comicVisible([n, width]) {
  const image = document.querySelector('[data-comic-page="' + n + '"] img');
  return (
    image?.naturalWidth === width &&
    getComputedStyle(image).visibility === 'visible' &&
    document.querySelector('[aria-label="漫画页码进度条"]')?.value === String(n)
  );
}

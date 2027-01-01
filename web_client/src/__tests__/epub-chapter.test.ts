import { epubChapter } from '../reader/readerChapter';
import type { FoliateBridge } from '../reader/foliateBridge';
// @ts-expect-error The reader loads the unbundled Foliate module.
import { TOCProgress } from '../../../assets/foliate-js/src/progress.js';
import { expect, it, vi } from 'vitest';
// @ts-expect-error Foliate is loaded in the reader frame as a plain JS module.
import { readChapter, scanEpubOutline } from '../../../assets/foliate-js/src/epub-outline.js';

function fixture() {
  const sections = [
    '<p>before</p><p id="a">alpha</p><p hidden>never</p>',
    '<p>🙂beta<br>gamma</p><script>never</script>',
    '<p>nonlinear</p>',
    '<p>last part</p><p id="b">next</p><p>epilogue</p>',
    '<p>last file</p>',
  ].map((text, index) => ({
    linear: index === 2 ? 'no' : 'yes',
    createDocument: vi.fn(async () => new DOMParser().parseFromString('<body>' + text + '</body>', 'text/html')),
  }));
  function resolveNavigation(href: string) {
    const [section, anchor] = href.split('#');
    return { index: Number(section), anchor: (doc: Document) => {
      if (!anchor) return 0;
      if (anchor !== 'cfi') return doc.getElementById(anchor);
      const range = doc.createRange();
      range.setStart(doc.body.querySelector('p')!.firstChild!, 4);
      range.collapse(true);
      return range;
    } };
  }
  return { book: { sections }, resolveNavigation };
}

it('reads from a publisher fragment across linear documents up to the next chapter and through the last spine', async () => {
  const view = fixture();
  expect(await readChapter(view, '0#a', { nextHref: '3#b' })).toBe('alpha\n🙂beta\ngamma\nlast part');
  expect(view.book.sections[2].createDocument).not.toHaveBeenCalled();
  expect(await readChapter(view, '3#b', { nextHref: null })).toBe('next\nepilogue\nlast file');
  expect(await readChapter(view, '0#a', { nextHref: '1' })).toBe('alpha');
  expect(await readChapter(view, 0)).toBe('before\nalpha');
});

it('honors inline CFI offsets and bounded previews without splitting emoji or reading later files', async () => {
  const view = fixture();
  expect(await readChapter(view, '0#a', { nextHref: '3#b', maxChars: 7 })).toBe('alpha\n');
  expect(view.book.sections[3].createDocument).not.toHaveBeenCalled();
  expect(await readChapter(view, '3#cfi', { nextHref: '3#b' })).toBe('part');
  expect(await readChapter(view, '0#a', { nextHref: '3#cfi' })).toBe('alpha\n🙂beta\ngamma\nlast');
});

it('does not silently widen or return partial chapter text on a broken boundary or unreadable file', async () => {
  const view = fixture();
  for (const nextHref of ['9', '3#missing', '0']) {
    expect(await readChapter(view, '1', { nextHref })).toBe('');
  }
  view.book.sections[1].createDocument.mockRejectedValue(new Error('missing'));
  await expect(readChapter(view, '0#a', { nextHref: '3#b' })).rejects.toThrow('missing');
});

it('uses reading order for automatic text and keeps a non-linear note standalone', async () => {
  const view = fixture();
  const chapterHrefs = ['3#b', '2', '3#cfi', '0#a', '0', '4'];
  expect(await readChapter(view, '0#a', { chapterHrefs })).toBe('alpha\n🙂beta\ngamma\nlast');
  expect(await readChapter(view, '3#cfi', { chapterHrefs })).toBe('part');
  expect(await readChapter(view, '3#b', { chapterHrefs })).toBe('next\nepilogue');
  expect(await readChapter(view, '2', { chapterHrefs })).toBe('nonlinear');
});

it('takes the child starting at a volume anchor and never consumes the rest of the volume', async () => {
  const view = fixture();
  const toc = [{ label: '卷一', href: '0#a', level: 1, subitems: [
    { label: '第一章', href: '0#a', level: 2 },
    { label: '第二章', href: '3#b', level: 2 },
  ] }, { label: '卷二', href: '4', level: 1 }];
  const bridge = {
    call: (_method: string, href: string, opts: unknown) => readChapter(view, href, opts),
  } as unknown as FoliateBridge;
  expect((await epubChapter(bridge, '0#a', toc)).text).toBe('alpha\n🙂beta\ngamma\nlast part');
  expect(await readChapter(view, '0#a', { nextHref: '4' })).toContain('epilogue');
  const progress = new TOCProgress();
  await progress.init({ toc, ids: ['0', '1', '2', '3', '4'],
    splitHref: (href: string) => href.split('#'), getFragment: () => null });
  expect(progress.getProgress(0)?.label).toBe('第一章');
  expect(progress.getProgress(1)?.label).toBe('第一章');
});

it('keeps long custom headings that match only at the end', async () => {
  const label = '第1章 ' + '长'.repeat(6000) + '末字';
  const doc = new DOMParser().parseFromString('<p>' + label + '</p><p hidden>' + label + '</p>', 'text/html');
  const view = {
    book: { sections: [{ createDocument: async () => doc }] },
    getSectionFractions: () => [{ fraction: 0 }],
    getCFI: () => 'epubcfi(/6/2!/4/2)',
  };
  const rows = await scanEpubOutline(view, { id: 'custom', pattern: '^第1章 .*末字$' });
  expect(rows).toEqual([expect.objectContaining({ label, href: view.getCFI() })]);
});

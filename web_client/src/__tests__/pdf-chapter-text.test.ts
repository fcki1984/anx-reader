import { expect, it, vi } from 'vitest';
import type { PDFDocumentProxy } from 'pdfjs-dist';
import { pdfChapterRange, readPdfChapter, readPdfOutline } from '../reader/pdfChapterText';

const doc = {
  numPages: 40,
  getOutline: async () => [
    { title: '跳出书外', dest: [40] },
    { title: '中篇', dest: [{ num: 13 }], items: [{ title: '第一节', dest: 'named' }] },
    { title: '后记', dest: [36] },
    { title: '第二节', dest: [31] },
  ],
  getDestination: async (name: string) => name === 'named' ? [2] : null,
  getPageIndex: async () => 2,
} as unknown as PDFDocumentProxy;

it('uses nested and named bookmarks in physical page order and reports shared pages', async () => {
  const outline = await readPdfOutline(doc);
  expect(outline?.[0].item.pageNumber).toBeNull();
  expect(outline?.[2].depth).toBe(1);
  const range = pdfChapterRange(outline, 21, doc.numPages);
  expect(range).toMatchObject({ first: 3, last: 31 });
  expect(range.description).toContain('中篇、第一节');
  expect(range.description).toContain('同一页');
  expect(pdfChapterRange(outline, 32, 40)).toMatchObject({ first: 32, last: 36 });
  expect(pdfChapterRange(outline, 40, 40)).toMatchObject({ first: 37, last: 40 });
  const read = vi.fn(async (p: number) => ({ text: '长'.repeat(6000) + '尾' + p }));
  const result = await readPdfChapter(range, read, new AbortController().signal);
  expect(read).toHaveBeenCalledTimes(29);
  expect(result.issue).toBe('');
  expect(result.text).toContain('第 3–31 页');
  expect(result.text).toContain('尾21');
  expect(result.text).toContain('尾3\n');
  expect(result.text.endsWith('尾31')).toBe(true);
  expect(result.text.match(/长/g)).toHaveLength(29 * 6000);
});

it('falls back only to the actual page before the first bookmark or without an outline', async () => {
  const outline = await readPdfOutline(doc);
  expect(pdfChapterRange(outline, 2, 40)).toMatchObject({ first: 2, last: 2, description: expect.stringContaining('首章之前') });
  expect(pdfChapterRange([], 1_000_000, 1_000_001)).toMatchObject({
    first: 1_000_000, last: 1_000_000, description: expect.stringContaining('没有有效目录'),
  });
  const broken = await readPdfOutline({ ...doc, getOutline: async () => { throw Error('offline'); } } as unknown as PDFDocumentProxy);
  expect(pdfChapterRange(broken, 2, 40).description).toContain('目录读取失败');
  expect(() => pdfChapterRange(outline, 41, 40)).toThrow('页数');
});

it('distinguishes empty and failed pages, reads through either, and cancels when the book closes', async () => {
  const range = pdfChapterRange(await readPdfOutline(doc), 40, 40);
  const read = async (p: number) => {
    if (p === 39) throw Error();
    return { text: p === 40 ? '最后' : ' ' };
  };
  const cancel = new AbortController();
  const result = await readPdfChapter(range, read, cancel.signal);
  expect(result.issue).toContain('第 37–38 页无可读文字');
  expect(result.issue).toContain('第 39 页读取失败');
  expect(result.text).toContain(result.issue);
  expect(result.text.endsWith('最后')).toBe(true);
  const empty = await readPdfChapter(pdfChapterRange([], 39, 40), read, cancel.signal);
  expect(empty.text).toBe('');
  expect(empty.issue).toContain('读取失败');
  const late = vi.fn(async () => { cancel.abort(); return { text: '晚到' }; });
  await expect(readPdfChapter(range, late, cancel.signal)).rejects.toMatchObject({ name: 'AbortError' });
  expect(late).toHaveBeenCalledOnce();
});

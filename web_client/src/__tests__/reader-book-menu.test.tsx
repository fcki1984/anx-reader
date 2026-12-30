import { act } from 'react';
import { createRoot } from 'react-dom/client';
import { afterEach, expect, it, vi } from 'vitest';
import type { CloudBook, CloudNote } from '../api/types';
import type { FoliateBridge, TocItem } from '../reader/foliateBridge';
import { epubChapter, pdfChapter } from '../reader/readerChapter';
import { useReaderBookMenu } from '../reader/ReaderBookMenu';

it('copies just the current EPUB chapter including its children, without a preview limit or jump', async () => {
  const part = 'chapter.xhtml#part';
  const end = 'chapter.xhtml#end';
  const child = 'epubcfi(/6/2!/4/2/1:0)';
  const toc: TocItem[] = [
    {
      href: part,
      label: 'Part',
      level: 1,
      subitems: [
        { href: child, label: 'Intro', level: 2 },
        { href: child, label: 'Alias', level: 2 },
        { href: 'other', label: 'Sibling', level: 2 },
      ],
    },
    { href: end, label: 'End', level: 1 },
  ];
  const long = '引文'.repeat(8000);
  const call = vi.fn(async () => ' ' + long + '\n');
  const theChapterContent = vi.fn(async () => 'Current spine ');
  const bridge = { call, theChapterContent } as unknown as FoliateBridge;
  expect(await epubChapter(bridge, part, toc)).toEqual({ text: long });
  expect(call).toHaveBeenLastCalledWith('getChapterContentByHref', part, { nextHref: end });
  await epubChapter(bridge, child, toc);
  expect(call).toHaveBeenLastCalledWith('getChapterContentByHref', child, { nextHref: 'other' });
  await epubChapter(bridge, end, toc);
  expect(call).toHaveBeenLastCalledWith('getChapterContentByHref', end, { nextHref: null });
  expect(theChapterContent).not.toHaveBeenCalled();
  expect(await epubChapter(bridge, undefined, [])).toEqual({ text: 'Current spine' });
  expect(theChapterContent).toHaveBeenCalledTimes(1);
  await epubChapter(bridge, child, toc, 6000);
  expect(call).toHaveBeenLastCalledWith('getChapterContentByHref', child, { nextHref: 'other', maxChars: 6000 });
  await epubChapter(bridge, undefined, [], 6000);
  expect(theChapterContent).toHaveBeenLastCalledWith({ maxChars: 6000 });
});

it.each([
  [6, 12, [8, 2, null, 5, 5, -4, 33], [5, 6, 7]],
  [8, 12, [5, 8], [8, 9, 10, 11, 12]],
  [1, 12, [4, 8], [1]],
  [1, 12, [], [1, 2, 3]],
  [4, 12, [], [3, 4, 5, 6]],
  [12, 12, [null, 200], [11, 12]],
  [29, 100, [2, 30], [27, 28, 29]],
  [13, 100, [1, 50], Array.from({ length: 15 }, (_, i) => i + 11)],
] as const)('uses the PDF boundary at page %i of %i (starts %j)', async (page, total, outline, expected) => {
  const read = vi.fn(async (n: number) => ' P' + n + '\n');
  const result = await pdfChapter(page, total, [...outline], read, new AbortController().signal);
  expect(read.mock.calls.flat()).toEqual(expected);
  expect(result.text).toBe(expected.map((n) => '[Page ' + n + ']\nP' + n).join('\n\n'));
  expect(result.range?.includes('仅复制部分')).toBe(total > 20);
});

it('skips empty PDF pages, caps at a whole character and stops a cancelled read', async () => {
  const controller = new AbortController();
  const read = vi.fn(async (n: number) => (n === 1 ? '  ' : 'a'.repeat(11990) + '🙂 next'));
  const result = await pdfChapter(1, 8, [1], read, controller.signal);
  expect(result.text).toBe('[Page 2]\n' + 'a'.repeat(11990));
  expect(result.range).toContain('仅复制部分');
  expect(read.mock.calls.flat()).toEqual([1, 2]);
  const cancelled = vi.fn(async () => {
    controller.abort();
    return 'stale';
  });
  await expect(pdfChapter(2, 5, [1], cancelled, controller.signal)).rejects.toThrow();
  expect(cancelled).toHaveBeenCalledTimes(1);
});

afterEach(() => {
  vi.restoreAllMocks();
  vi.unstubAllGlobals();
});

function stubDialog() {
  return Object.assign(document.createElement('dialog').constructor.prototype, {
    showModal(this: HTMLDialogElement) {
      this.open = true;
    },
    close(this: HTMLDialogElement) {
      this.open = false;
    },
  });
}

it('checks only the open menu, drops late page matches and restores focus after a bookmark action', async () => {
  vi.stubGlobal('IS_REACT_ACT_ENVIRONMENT', true);
  const modal = stubDialog();
  const host = document.createElement('div');
  document.body.append(host);
  const root = createRoot(host);
  const change = vi.fn();
  const note = { noteKey: 'on-first-page', serverSeq: 13 } as CloudNote;
  const first = vi.fn(async () => note);
  let resolve!: (note: CloudNote) => void;
  const slow = vi.fn(() => new Promise<CloudNote>((done) => { resolve = done; }));
  const next = vi.fn(async () => undefined);
  const retry = vi.fn(async () => note).mockRejectedValueOnce(Error('read failed'));
  type Props = { locate: () => Promise<CloudNote | undefined>; busy?: boolean };
  function Reader({ locate, busy = false }: Props) {
    const menu = useReaderBookMenu({} as CloudBook, undefined, () => {}, true, { locate, change, busy });
    return <>{menu.button}{menu.layer}</>;
  }
  const render = (props: Props) => act(async () => root.render(<Reader {...props} />));
  const open = () => act(async () => host.querySelector('button')!.click());
  const button = (text: string) =>
    [...host.querySelectorAll<HTMLButtonElement>('dialog button')].find((b) => b.textContent === text)!;
  try {
    await render({ locate: first });
    expect(first).not.toHaveBeenCalled();
    await open();
    expect(button('移除书签').disabled).toBe(false);
    expect(button('复制本章内容')).toBeDefined();
    expect(button('书籍详情')).toBeDefined();
    await render({ locate: slow });
    expect(button('移除书签')).toBeUndefined();
    expect(button('正在读取书签…').disabled).toBe(true);
    await render({ locate: next });
    await act(async () => resolve(note));
    expect(button('移除书签')).toBeUndefined();
    await act(async () => button('添加书签').click());
    expect(change).toHaveBeenLastCalledWith(undefined);
    expect(host.querySelector('dialog')).toBeNull();
    expect(document.activeElement).toBe(host.querySelector('button'));
    await render({ locate: retry });
    await open();
    expect(button('添加书签')).toBeUndefined();
    await act(async () => button('重试读取书签').click());
    await render({ locate: retry, busy: true });
    expect(button('正在保存书签…').disabled).toBe(true);
    await render({ locate: retry });
    await act(async () => button('移除书签').click());
    expect(change).toHaveBeenLastCalledWith(note);
    expect(change).toHaveBeenCalledTimes(2);
  } finally {
    await act(async () => root.unmount());
    host.remove();
    delete modal.showModal;
    delete modal.close;
  }
});

it('never writes denied, empty, failed or abandoned chapters, and ignores repeated clicks', async () => {
  vi.stubGlobal('IS_REACT_ACT_ENVIRONMENT', true);
  const writeText = vi.fn(async (_text: string) => {});
  vi.stubGlobal('navigator', { clipboard: { writeText } });
  const modal = stubDialog();
  const host = document.createElement('div');
  const root = createRoot(host);
  const load = vi.fn(async () => ({ text: 'data' }));
  function Reader({ allowed = true }: { allowed?: boolean }) {
    const menu = useReaderBookMenu({} as CloudBook, load, () => {}, allowed);
    return (
      <>
        {menu.button}
        {menu.layer}
      </>
    );
  }
  const action = () =>
    [...host.querySelectorAll('dialog button')].find(
      (b) => b.textContent?.includes('复制本章内容') || b.textContent?.includes('正在读取本章'),
    ) as HTMLButtonElement | undefined;
  const click = async (target: HTMLButtonElement) =>
    act(async () => {
      target.click();
    });
  try {
    await act(async () => root.render(<Reader allowed={false} />));
    await click(host.querySelector('button')!);
    expect(action()).toBeUndefined();
    expect(host.textContent).toContain('未授予复制权限');
    expect(host.textContent).not.toContain('书签');
    expect(host.textContent).toContain('书籍详情');
    expect(load).not.toHaveBeenCalled();
    await act(async () => root.render(<Reader />));
    load.mockResolvedValueOnce({ text: '  ' });
    await click(action()!);
    expect(host.textContent).toContain('没有可复制的文字');
    load.mockRejectedValueOnce(Error('page read'));
    await click(action()!);
    expect(host.textContent).toContain('无法读取本章');
    let resolve!: (value: { text: string }) => void;
    load.mockImplementationOnce(
      () =>
        new Promise((r) => {
          resolve = r;
        }),
    );
    await act(async () => {
      action()!.click();
      action()!.click();
    });
    expect(load).toHaveBeenCalledTimes(3);
    await click(host.querySelector('dialog button[aria-label="关闭更多"]')!);
    await act(async () => resolve({ text: 'abandoned' }));
    expect(writeText).not.toHaveBeenCalled();
    await click(host.querySelector('button')!);
    load.mockImplementationOnce(
      () =>
        new Promise((r) => {
          resolve = r;
        }),
    );
    await click(action()!);
    await act(async () => root.render(<Reader allowed={false} />));
    await act(async () => resolve({ text: 'revoked' }));
    expect(action()).toBeUndefined();
    expect(writeText).not.toHaveBeenCalled();
    await act(async () => root.render(<Reader />));
    writeText.mockRejectedValueOnce(Error('clipboard denied'));
    await click(action()!);
    expect(host.textContent).toContain('剪贴板权限');
    await click(action()!);
    expect(writeText).toHaveBeenLastCalledWith('data');
    expect(host.textContent).toContain('已复制 4 个字符');
    expect(host.querySelector('dialog')).toBeNull();
  } finally {
    await act(async () => root.unmount());
    delete modal.showModal;
    delete modal.close;
  }
});

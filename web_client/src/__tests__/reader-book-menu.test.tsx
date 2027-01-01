import { act } from 'react';
import { createRoot } from 'react-dom/client';
import { afterEach, expect, it, vi } from 'vitest';
import type { CloudBook, CloudNote } from '../api/types';
import type { FoliateBridge, TocItem } from '../reader/foliateBridge';
import { epubChapter } from '../reader/readerChapter';
import { useReaderBookMenu } from '../reader/ReaderBookMenu';

it('sends distinct chapter anchors for automatic context without a preview limit or jump', async () => {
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
  const chapterHrefs = [part, child, 'other', end];
  const long = '引文'.repeat(8000);
  const call = vi.fn(async () => ' ' + long + '\n');
  const theChapterContent = vi.fn(async () => 'Current spine ');
  const bridge = { call, theChapterContent } as unknown as FoliateBridge;
  expect(await epubChapter(bridge, part, toc)).toEqual({ text: long });
  expect(call).toHaveBeenLastCalledWith('getChapterContentByHref', part, { chapterHrefs });
  await epubChapter(bridge, child, toc);
  expect(call).toHaveBeenLastCalledWith('getChapterContentByHref', child, { chapterHrefs });
  await epubChapter(bridge, end, toc);
  expect(call).toHaveBeenLastCalledWith('getChapterContentByHref', end, { chapterHrefs });
  await epubChapter(bridge, 'unknown', toc);
  expect(call).toHaveBeenLastCalledWith('getChapterContentByHref', 'unknown', { chapterHrefs: undefined });
  expect(theChapterContent).not.toHaveBeenCalled();
  expect(await epubChapter(bridge, undefined, [])).toEqual({ text: 'Current spine' });
  expect(theChapterContent).toHaveBeenCalledTimes(1);
  await epubChapter(bridge, child, toc, 6000);
  expect(call).toHaveBeenLastCalledWith('getChapterContentByHref', child, { chapterHrefs, maxChars: 6000 });
  await epubChapter(bridge, undefined, [], 6000);
  expect(theChapterContent).toHaveBeenLastCalledWith({ maxChars: 6000 });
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
    const menu = useReaderBookMenu({} as CloudBook, () => {}, { locate, change, busy });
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
    expect(button('复制本章内容')).toBeUndefined();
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

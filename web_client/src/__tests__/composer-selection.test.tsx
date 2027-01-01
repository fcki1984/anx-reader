import { act, type ComponentProps } from 'react';
import { createRoot } from 'react-dom/client';
import { afterEach, beforeEach, expect, it, vi } from 'vitest';
import { Composer } from '../components/Composer';

type Props = ComponentProps<typeof Composer>;
const title = '海上行记' + '很长的书名'.repeat(35) + '末卷';
const passage = '开头\n\n' + '原文保留分段。'.repeat(850) + '\n<img src="literal">\n选文末句';
const draft = '这段话与上一章有什么关系？';
const dialog = HTMLDialogElement.prototype;
const { showModal, close } = dialog;
let root: ReturnType<typeof createRoot>;
let target: HTMLElement;

beforeEach(() => {
  vi.stubGlobal('IS_REACT_ACT_ENVIRONMENT', true);
  dialog.showModal = function () { this.open = true; };
  dialog.close = function () { this.open = false; };
  target = document.createElement('main');
  document.body.append(target);
  root = createRoot(target);
});

afterEach(async () => {
  await act(async () => root.unmount());
  target.remove();
  dialog.showModal = showModal;
  dialog.close = close;
  vi.unstubAllGlobals();
});

function fixture(): Props {
  return {
    input: { scope: 'first', value: draft, onChange: vi.fn() },
    permissions: {
      options: { searchBook: true },
      change: vi.fn(), setOptions: vi.fn(), remember: vi.fn(), initialSettings: undefined,
      controls: <></>, allOff: false, blocked: vi.fn(), thoughtRetry: vi.fn(),
      web: { inherited: true, defaultEnabled: false, reset: vi.fn() },
    },
    disabled: false,
    streaming: false,
    send: vi.fn(),
    quotes: [{ text: passage }],
    removeQuote: vi.fn(),
    bookTitle: title,
    refs: {
      scope: 'first', book: 'book', items: [], saved: [], choose: vi.fn(), hasItems: false,
      pinIds: undefined, question: vi.fn(), attach: vi.fn(), committed: vi.fn(), unpin: vi.fn(),
    },
    referencesDisabled: false,
    image: {
      draft: {
        image: undefined, upload: undefined, reading: false, warning: '',
        remove: vi.fn(), select: vi.fn(), attach: vi.fn(), sending: vi.fn(), preview: vi.fn(), settled: vi.fn(),
      },
      disabled: false,
    },
    imageScope: 'first',
    imageBusy: false,
    association: null,
    children: null,
  };
}

const render = (props: Props) => act(async () => root.render(<Composer {...props} />));
const button = (label: string) => target.querySelector<HTMLButtonElement>(`button[aria-label="${label}"]`)!;
const click = (node: HTMLElement) => act(async () => node.click());
const input = () => target.querySelector('textarea')!;

it.each([
  { book: true, source: '第七章 · 渡口' },
  { book: false, source: '第 382 页' },
])('keeps book, source and the complete unmodified selection together (reader=$book)', async ({ book, source }) => {
  const props = { ...fixture(), book, quotes: [{ text: passage, chapter: source }], openBook: book ? undefined : vi.fn() };
  await render(props);
  const materials = target.querySelector('.anx-composer-references')!;
  const heading = materials.querySelector<HTMLElement>('.anx-composer-book')!;
  const selection = materials.querySelector('section[aria-label="本轮选文"]')!;
  expect(heading.nextElementSibling).toBe(selection);
  expect(heading.textContent).toContain(title);
  expect(heading.title).toContain(title);
  expect(heading.tagName).toBe(book ? 'SPAN' : 'BUTTON');
  expect(selection.textContent).toContain(source);
  expect(selection.querySelector('blockquote')?.textContent).toBe(passage);
  expect(button('展开选文').getAttribute('aria-haspopup')).toBe('dialog');
  expect(button('移除选文').textContent).toContain('移除');
  await click(button('展开选文'));
  const preview = target.querySelector('dialog[open][aria-label="选文全文"]')!;
  expect(preview.querySelector('strong')?.textContent).toBe('《' + title + '》');
  expect(preview.querySelector('p')?.textContent).toBe(source);
  expect(preview.querySelector('blockquote')?.textContent).toBe(passage);
  expect(preview.querySelector('img')).toBeNull();
  await click(button('关闭选文全文'));
  expect(target.querySelector('dialog')).toBeNull();
  expect(input().value).toBe(draft);
  expect(props.removeQuote).not.toHaveBeenCalled();
  if (props.openBook) {
    await click(heading);
    expect(props.openBook).toHaveBeenCalledOnce();
  }
  expect(props.send).not.toHaveBeenCalled();
  expect(props.input.onChange).not.toHaveBeenCalled();
});

it('dismisses the old preview on a scope change and removes only the currently shown passage', async () => {
  const first = fixture();
  await render({ ...first, quotes: [{ text: passage, chapter: '原章节' }] });
  await click(button('展开选文'));
  const next = fixture();
  next.refs.scope = 'other-branch';
  next.input = { ...next.input, scope: 'other-branch', value: '第二份草稿' };
  next.quotes = [{ text: '另一段选文', chapter: '另一章' }];
  await render(next);
  expect(target.querySelector('dialog')).toBeNull();
  expect(target.textContent).not.toContain('原章节');
  expect(target.textContent).not.toContain('选文末句');
  expect(target.textContent).toContain('另一章');
  await click(button('展开选文'));
  await act(async () => {
    target.querySelector('dialog')!.dispatchEvent(new Event('cancel', { cancelable: true }));
  });
  expect(target.querySelector('dialog')).toBeNull();
  await click(button('移除选文'));
  expect(first.removeQuote).not.toHaveBeenCalled();
  expect(next.removeQuote).toHaveBeenCalledOnce();
  await render({ ...next, quotes: [] });
  expect(target.querySelector('.anx-composer-selection')).toBeNull();
  expect(target.textContent).not.toContain('另一章');
  expect(input().value).toBe('第二份草稿');
  expect(next.send).not.toHaveBeenCalled();
});

it('reveals a newly selected passage without resetting the materials scroll while typing', async () => {
  const props = fixture();
  await render(props);
  const materials = target.querySelector<HTMLElement>('.anx-composer-references')!;
  materials.scrollTop = 120;
  await render({ ...props, input: { ...props.input, value: draft + '再想想。' } });
  expect(materials.scrollTop).toBe(120);
  await render({ ...props, quotes: [{ text: '刚刚选中的另一段话' }] });
  expect(materials.scrollTop).toBe(0);
  materials.scrollTop = 70;
  await render({ ...props, quotes: [{ text: '刚刚选中的另一段话', chapter: '另一页' }] });
  expect(materials.scrollTop).toBe(0);
});

it('other books, images and pinned references keep separate actions alongside a selection', async () => {
  const props = fixture();
  const books = [
    { bookKey: 'one', title: '同名书', detail: '甲 · EPUB', fileSha256: 'a' },
    { bookKey: 'two', title: '同名书', detail: '乙 · PDF', fileSha256: 'b' },
  ];
  props.permissions.options.otherBooks = books;
  props.refs.saved = [{ label: '固定来源', pin: 'pinned', text: '固定材料' }];
  props.refs.items = [{ label: title, text: '另一份参考材料' }];
  props.image.draft.image = 'data:image/png;base64,AAAA';
  await render(props);
  await click(button('移除《同名书》甲 · EPUB'));
  expect(props.permissions.change).toHaveBeenCalledWith({ searchBook: true, otherBooks: [books[1]] });
  await click(button('移除附图'));
  expect(props.image.draft.remove).toHaveBeenCalledOnce();
  await click(button('取消固定'));
  expect(props.refs.unpin).toHaveBeenCalledWith('pinned');
  await click(target.querySelector<HTMLButtonElement>('.anx-composer-reference:last-child button')!);
  expect(target.querySelector('dialog strong')?.textContent).toBe(title);
  expect(target.querySelector('dialog p')?.textContent).toBe('另一份参考材料');
  await click(button('关闭引用预览'));
  await click(button('移除引用'));
  expect(props.refs.choose).toHaveBeenCalledWith([]);
  expect(props.removeQuote).not.toHaveBeenCalled();
  expect(input().value).toBe(draft);
  expect(props.send).not.toHaveBeenCalled();
});

it('does not invent a source for an old quote or hide its book in library mode', async () => {
  const props = { ...fixture(), quotes: [{ text: '旧选文' }], library: true, leaveLibrary: vi.fn() };
  await render(props);
  expect(target.querySelector('.anx-selection-heading > span')?.textContent).toBe('选文');
  expect(target.querySelector('.anx-composer-book')?.textContent).toContain(title);
  await click(button('展开选文'));
  expect(target.querySelector('dialog p')).toBeNull();
  expect(target.querySelector('dialog blockquote')?.textContent).toBe('旧选文');
  await click(button('关闭选文全文'));
  await click(button('退出全库范围'));
  expect(props.leaveLibrary).toHaveBeenCalledOnce();
  expect(props.removeQuote).not.toHaveBeenCalled();
  await click(button('发送'));
  expect(props.send).toHaveBeenCalledOnce();
});

it('keeps the quoted page distinct from an attached PDF original that needs review', async () => {
  const props = fixture();
  props.quotes[0].chapter = '第 8 页';
  const issue = '接收原图的模型已变化，请重新选择原页或移除。';
  props.pdf = {
    scope: 'pdf-draft',
    pageCount: 1_000_001,
    current: 8,
    page: 9,
    choice: { scope: 'pdf-draft', page: 9, target: 'original' },
    destination: '另一模型',
    title,
    issue,
    issueFor: () => issue,
    attach: vi.fn(),
    remove: vi.fn(),
  };
  await render({ ...props, imageBusy: true });
  expect(target.querySelector<HTMLInputElement>('[aria-label="PDF 实际页码"]')?.max).toBe('1000001');
  const original = target.querySelector('[data-pdf-original]')!;
  expect(original.textContent).toContain('第 9 页');
  expect(original.querySelector('[role="alert"]')?.textContent).toBe(issue);
  expect(button('发送').disabled).toBe(true);
  expect(button('移除 PDF 原图').disabled).toBe(true);
  await render(props);
  await click(button('移除 PDF 原图'));
  expect(props.pdf.remove).toHaveBeenCalledOnce();
  expect(props.removeQuote).not.toHaveBeenCalled();
  expect(target.querySelector('.anx-selection-heading')?.textContent).toContain('第 8 页');
  expect(input().value).toBe(draft);
  expect(props.send).not.toHaveBeenCalled();
});

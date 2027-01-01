import { act, type ReactNode } from 'react';
import { createRoot } from 'react-dom/client';
import { MemoryRouter, Route as RouterRoute, Routes, useLocation } from 'react-router-dom';
import { QueryClient, QueryClientProvider } from '@tanstack/react-query';
import { afterEach, beforeEach, expect, it, vi } from 'vitest';
import { api } from '../api/client';
import type { CloudBook } from '../api/types';
import { canOpenCitation, CitationPreview } from '../components/CitationPreview';
import { NotePreview } from '../components/NotePreview';
import { ThoughtReference } from '../reader/ThoughtReference';
import { notePassage } from '../reader/noteReference';
import { GlobalSearchModal, searchDestination } from '../components/GlobalSearchModal';
import { encodePdfPageCfi, extractPdfPageNumber } from '../reader/locators';

const { open, destroy } = vi.hoisted(() => ({ open: vi.fn(), destroy: vi.fn() }));
vi.mock('pdfjs-dist/legacy/build/pdf.mjs', () => ({ PasswordResponses: {} }));
vi.mock('../reader/PdfReaderView', () => ({
  openPdfFile: open,
  PdfPageCanvas: ({ pageNumber, focusedMatch }: { pageNumber: number; focusedMatch?: unknown }) =>
    <div data-page={pageNumber} data-match={JSON.stringify(focusedMatch)} />,
}));

const book = { bookKey: 'md5:abc', fileMd5: 'abc', fileSha256: 'edition', filePath: 'book.pdf',
  format: 'pdf', title: 'PDF', author: '作者', hasFile: true, isDeleted: false } as CloudBook;
const citation = { bookKey: book.bookKey, bookTitle: book.title, locator: 'pdf-sel:v1:p=2&s=0&e=2',
  chapter: '章', excerpt: '原文', index: 1, fileSha256: book.fileSha256!, format: 'pdf' };
let host: HTMLElement, root: ReturnType<typeof createRoot>, client: QueryClient;
let route: ReturnType<typeof useLocation>;
function Route() {
  route = useLocation();
  return null;
}
async function render(child: ReactNode) {
  await act(async () => root.render(<MemoryRouter><QueryClientProvider client={client}>
    <Route />{child}
  </QueryClientProvider></MemoryRouter>));
}
const dialog = () => host.querySelector('dialog[aria-label="PDF 原页"]');
const button = (label: string, parent: ParentNode = dialog() ?? host) =>
  [...parent.querySelectorAll('button')].find((b) => b.textContent === label)!;
const page = () => dialog()?.querySelector<HTMLElement>('[data-page]')?.dataset;
const click = (label: string) => act(async () => button(label).click());
async function until(test: () => unknown) {
  for (let i = 0; i < 80 && !test(); i++)
    await act(async () => { await new Promise((resolve) => setTimeout(resolve, 10)); });
  expect(test()).toBeTruthy();
}
beforeEach(() => {
  vi.stubGlobal('IS_REACT_ACT_ENVIRONMENT', true);
  vi.stubGlobal('ResizeObserver', class { observe() {} disconnect() {} });
  Object.assign(HTMLDialogElement.prototype, { showModal() {}, close() {} });
  host = document.createElement('main');
  document.body.append(host);
  root = createRoot(host);
  client = new QueryClient();
  vi.spyOn(api, 'getBook').mockResolvedValue(book);
  open.mockImplementation(() => ({ promise: Promise.resolve({ numPages: 3 }), destroy }));
});
afterEach(() => {
  act(() => root.unmount());
  host.remove();
  client.clear();
  vi.restoreAllMocks();
  vi.clearAllMocks();
  vi.unstubAllGlobals();
});

it('keeps the selection and citation open on cancel, and only continues on explicit confirmation', async () => {
  const move = vi.fn(), close = vi.fn();
  await render(<CitationPreview citation={citation} currentBook={book.bookKey} currentSha={book.fileSha256}
    onContinue={move} onClose={close} />);
  expect(open).not.toHaveBeenCalled();
  await click('预览 PDF 原页');
  await until(page);
  expect(page()?.page).toBe('2');
  await click('上一页');
  expect(button('上一页').disabled).toBe(true);
  await click('下一页');
  await click('下一页');
  expect(button('下一页').disabled).toBe(true);
  expect(page()?.page).toBe('3');
  act(() => { dialog()!.dispatchEvent(new Event('cancel', { cancelable: true })); });
  expect(close).not.toHaveBeenCalled();
  expect(destroy).toHaveBeenCalledOnce();
  await click('预览 PDF 原页');
  await until(page);
  await click('下一页');
  await click('第 3 / 3 页');
  expect(page()?.page).toBe('2');
  expect(move).not.toHaveBeenCalled();
  await click('从这里继续读');
  expect(move).toHaveBeenCalledWith(citation);
  expect(close).toHaveBeenCalledOnce();
});

it('returns from a neighbouring note page with the original list state and verified version', async () => {
  const remember = vi.fn(() => 'saved-list');
  await render(<NotePreview book={book} note={{ ...citation, content: '选文', cfi: citation.locator }}
    close={vi.fn()} onContinue={remember} />);
  await click('预览 PDF 原页');
  await until(page);
  await click('下一页');
  expect(remember).not.toHaveBeenCalled();
  expect(route.pathname).toBe('/');
  await click('从这里继续读');
  expect(route.state).toEqual({ notesPage: 'saved-list' });
  expect(new URLSearchParams(route.search).get('cfi')).toBe(encodePdfPageCfi(3));
  expect(new URLSearchParams(route.search).get('sha')).toBe('edition');
});

it('blocks mismatched editions, pages after EOF and replacements made during preview', async () => {
  const move = vi.fn();
  const ui = (locator: string) => <CitationPreview citation={{ ...citation, locator }}
    onContinue={move} onClose={vi.fn()} />;
  vi.mocked(api.getBook).mockResolvedValueOnce({ ...book, fileSha256: 'other' });
  await render(ui(citation.locator));
  await click('预览 PDF 原页');
  await until(() => dialog()?.querySelector('[role=alert]'));
  expect(open).not.toHaveBeenCalled();
  await render(ui(encodePdfPageCfi(4)));
  await until(() => dialog()?.textContent?.includes('超出文档范围'));
  expect(button('从这里继续读')).toBeUndefined();
  await render(ui(citation.locator));
  await until(page);
  vi.mocked(api.getBook).mockResolvedValueOnce({ ...book, filePath: 'replacement.pdf' });
  await click('从这里继续读');
  expect(dialog()?.textContent).toContain('版本已变化');
  expect(move).not.toHaveBeenCalled();
});

it.each([false, true])('keeps global match focus only on its physical page (legacy original page %s)', async (legacy) => {
  vi.spyOn(api, 'semanticStatus').mockResolvedValue({
    runtime: false, selected: 'off', books: 0, failed: 0, paused: false, running: false, models: [],
  });
  vi.spyOn(api, 'searchLibrary').mockResolvedValue({
    query: 'same', count: 1, scope: 'passages',
    status: { totalBooks: 1, indexedBooks: 1, totalPassages: 1, lastIndexedAtMs: 1 },
    hits: [{ ...citation, title: book.title, entityKey: 'key', entityType: 'passage', locator: legacy ? 'pdf-page:2' : encodePdfPageCfi(2),
      sectionIndex: 1, sectionTotal: 3, rank: 0, preview: 'same same', matchOffset: 5,
      snippet: { pre: 'same ', match: 'same', post: '' } }],
  });
  const result = () => host.querySelector<HTMLButtonElement>('[data-testid="global-search-hit-0"]');
  const close = vi.fn();
  await render(<GlobalSearchModal initialQuery="same" open onClose={close} rememberShelf={() => 'list'} />);
  await until(result);
  await act(async () => result()!.click());
  await click('预览 PDF 原页');
  await until(page);
  expect(JSON.parse(page()!.match!).source.before).toBe('same ');
  if (!legacy) {
    await click('下一页');
    expect(page()?.match).toBeUndefined();
  }
  expect(close).not.toHaveBeenCalled();
  await click('从这里继续读');
  if (legacy) expect(route.state.pdfSearchQuote.before).toBe('same ');
  else expect(route.state).toEqual({ shelfPage: 'list' });
  expect(new URLSearchParams(route.search).get('cfi')).toBe(encodePdfPageCfi(legacy ? 2 : 3));
  expect(close).toHaveBeenCalledOnce();
});

it('uses the open reader jump callback for a thought citing the current PDF', async () => {
  const jump = vi.fn();
  const passage = notePassage(book, { cfi: citation.locator, chapter: citation.chapter, content: '选文' });
  await act(async () => root.render(<MemoryRouter initialEntries={['/read/md5%3Aabc']}>
    <Routes><RouterRoute path="/read/:bookKey" element={<ThoughtReference passage={passage} onOpen={jump} />} /></Routes>
  </MemoryRouter>));
  await act(async () => host.querySelector('button')!.click());
  await click('在参考窗打开原书');
  await until(() => host.querySelector('[data-page]'));
  await click('下一页');
  expect(jump).not.toHaveBeenCalled();
  await click('从这里继续读');
  expect(jump).toHaveBeenCalledWith(book, { ...passage, cfi: encodePdfPageCfi(3) });
  expect(host.querySelector('dialog')).toBeNull();
});

it.each(['pdf-page:2', 'pdf-dest:p=2', 'pdf-dest:p=2&y=0.2500', 'pdf-dest:p=2&ocr=0,4&partial=1'])(
  'previews a legacy PDF locator in the current book and continues with a physical page CFI (%s)', async (locator) => {
    const move = vi.fn();
    const item = { ...citation, locator, format: undefined };
    await render(<CitationPreview citation={item} currentBook={book.bookKey} currentSha={book.fileSha256}
      sourceFormat="PDF" onContinue={move} onClose={vi.fn()} />);
    expect(button('预览 PDF 原页')).toBeDefined();
    await click('预览 PDF 原页');
    await until(page);
    expect(page()?.page).toBe('2');
    expect(move).not.toHaveBeenCalled();
    await click('从这里继续读');
    expect(move).toHaveBeenCalledWith(expect.objectContaining({ locator: encodePdfPageCfi(2) }));
    await click('从这里继续读');
    expect(move.mock.calls[1][0].locator).toBe(encodePdfPageCfi(2));
  },
);

it.each(['pdf-page:2', 'pdf-dest:p=2'])('opens another book at its legacy PDF page (%s)', async (locator) => {
  await render(<CitationPreview citation={{ ...citation, locator, format: undefined }}
    currentBook="different" onClose={vi.fn()} />);
  expect(button('打开原书核对')).toBeDefined();
  await click('打开原书核对');
  await until(() => host.querySelector('[data-page="2"]'));
  expect(route.pathname).toBe('/');
  await click('从这里继续读');
  expect(new URLSearchParams(route.search).get('cfi')).toBe(encodePdfPageCfi(2));
  expect(new URLSearchParams(route.search).get('sha')).toBe('edition');
});

it('rejects invalid legacy anchors without interpreting a page prefix or following links', () => {
  expect(canOpenCitation({ ...citation, locator: 'pdf-dest:p=9' })).toBe(true);
  expect(canOpenCitation({ ...citation, format: 'epub', locator: 'pdf-page:2' })).toBe(false);
  for (const locator of [
    'pdf-page:0', 'pdf-page:-1', 'pdf-page:2.5', 'pdf-page:2&y=0', 'pdf-page:9007199254740991',
    'pdf-dest:p=2junk', 'pdf-dest:p=0', 'pdf-dest:p=2&p=3', 'pdf-dest:p=2&y=1.1',
    'pdf-dest:p=2&ocr=4,3&partial=1', 'pdf-dest:p=2&ocr=1,3&partial=2', 'pdf-dest:p=1&id=pdf_toc_0',
    'pdf-dest:p=2&to=https://example.test', 'https://example.test/pdf-page:2', '//example.test',
  ]) {
    expect(canOpenCitation({ ...citation, locator }), locator).toBe(false);
    expect(extractPdfPageNumber(locator), locator).toBeNull();
  }
});

it('normalizes legacy page links from global search and notes', async () => {
  const locator = 'pdf-dest:p=2';
  const hit = { ...citation, locator, entityType: 'passage' as const, title: book.title, entityKey: 'key',
    snippet: { pre: '', match: '文', post: '' }, sectionIndex: 1, sectionTotal: 3, rank: 0 };
  expect(searchDestination({ ...hit, locator: 'pdf-dest:p=2x' })).toBeUndefined();
  expect(new URL(searchDestination(hit)!, 'https://example.test').searchParams.get('cfi')).toBe(encodePdfPageCfi(2));
  await render(<NotePreview book={book} note={{ ...citation, content: '选文', cfi: locator }} close={vi.fn()} />);
  await click('从这里继续读');
  expect(new URLSearchParams(route.search).get('cfi')).toBe(encodePdfPageCfi(2));
});

it('keeps legacy page links bound to their PDF format, file version and page count', async () => {
  const item = { ...citation, locator: 'pdf-page:4', format: undefined };
  const ui = (sourceFormat: string, currentSha: string) => <CitationPreview citation={item}
    currentBook={book.bookKey} currentSha={currentSha} sourceFormat={sourceFormat}
    onContinue={vi.fn()} onClose={vi.fn()} />;
  await render(ui('epub', 'edition'));
  expect(button('从这里继续读')).toBeUndefined();
  await render(ui('pdf', 'later'));
  expect(button('预览 PDF 原页')).toBeUndefined();
  expect(button('从这里继续读')).toBeUndefined();
  await render(ui('pdf', 'edition'));
  await click('预览 PDF 原页');
  await until(() => dialog()?.textContent?.includes('超出文档范围'));
  expect(button('从这里继续读')).toBeUndefined();
});

import { act } from 'react';
import { createRoot } from 'react-dom/client';
import { QueryClient, QueryClientProvider } from '@tanstack/react-query';
import { afterEach, beforeEach, expect, it, vi } from 'vitest';
import type { CloudBook } from '../api/types';
import { endCloudVisit } from '../api/cloudConnection';
import { TrashActions, trashRequests, type TrashSelection } from '../components/TrashActions';
import { patchDetails, shelfError } from '../components/ShelfDialogs';

const sample = { bookKey: 'book', title: '旧书', format: 'epub', deleteHlc: 'v1', metaHlc: 'm1' } as CloudBook;
const done = vi.fn(), close = vi.fn(), send = vi.fn();
let host: HTMLElement, root: ReturnType<typeof createRoot>, client: QueryClient;
let receipt: { message: string; onClick?: () => void } | undefined;
const notice = (e: Event) => { receipt = (e as CustomEvent).detail; };
beforeEach(() => {
  vi.stubGlobal('IS_REACT_ACT_ENVIRONMENT', true);
  vi.stubGlobal('fetch', send);
  Object.assign(HTMLDialogElement.prototype, { showModal() {}, close() {} });
  host = document.createElement('main');
  root = createRoot(host);
  client = new QueryClient();
  receipt = undefined;
  window.addEventListener('anx:notice', notice);
});
afterEach(() => {
  window.removeEventListener('anx:notice', notice);
  act(() => root.unmount());
  client.clear();
  vi.resetAllMocks();
  vi.unstubAllGlobals();
});

async function render(selection: TrashSelection) {
  await act(async () => root.render(<QueryClientProvider client={client}>
    <TrashActions selection={selection} close={close} done={done} />
  </QueryClientProvider>));
  return [...host.querySelectorAll('button')].find((b) => b.textContent?.startsWith('确认'))!;
}

it('splits the serialized selection by UTF-8 bytes without losing escaped names or version stamps', () => {
  const versions = { 书: '甲'.repeat(800_000), 'another\"\\book': '乙'.repeat(800_000), final: 'v1' };
  const batches = trashRequests('restore', versions);
  expect(batches).toHaveLength(2);
  expect(batches.every((s) => new TextEncoder().encode(s).length <= 4 * 1024 ** 2)).toBe(true);
  expect(Object.assign({}, ...batches.map((s) => JSON.parse(s).books))).toEqual(versions);
  expect(() => trashRequests('expire', { item: '' })).toThrow(/版本/);
});

it('does not send permanent deletion on opening or cancelling its confirmation', async () => {
  const confirm = await render({ action: 'expire', books: [{ ...sample, isDeleted: true }] });
  expect(confirm.textContent).toContain('永久删除');
  await act(async () => [...host.querySelectorAll('button')].find((b) => b.textContent === '取消')!.click());
  expect(close).toHaveBeenCalledOnce();
  expect(send).not.toHaveBeenCalled();
});

it('undo restores only the versions confirmed by the server, leaving changed or expired books alone', async () => {
  send.mockResolvedValueOnce(Response.json({ versions: { book: 'new' }, skipped: 1 }))
    .mockResolvedValueOnce(Response.json({ versions: { book: 'restored' }, skipped: 0 }));
  const confirm = await render({ action: 'trash', books: [sample, { ...sample, bookKey: 'other' }] });
  await act(async () => confirm.click());
  expect(JSON.parse(send.mock.calls[0][1].body)).toEqual({ action: 'trash', books: { book: 'v1', other: 'v1' } });
  expect(receipt?.message).toContain('跳过已变动或过期的 1 本');
  await act(async () => receipt!.onClick!());
  expect(JSON.parse(send.mock.calls[1][1].body)).toEqual({ action: 'restore', books: { book: 'new' } });
  expect(done).toHaveBeenCalledOnce();
});

it('stops a large selection after an uncertain result and never replays a confirmed request', async () => {
  const books = ['book', 'b', 'c'].map(bookKey => ({ ...sample, bookKey, isDeleted: true, deleteHlc: '甲'.repeat(760_000) }));
  send.mockResolvedValueOnce(Response.json({ versions: { book: 'new' }, skipped: 0 }))
    .mockResolvedValueOnce(Response.json({}, { status: 500 }));
  const confirm = await render({ action: 'expire', books });
  await act(async () => confirm.click());
  expect(send).toHaveBeenCalledTimes(2);
  expect(confirm.disabled).toBe(true);
  expect(host.querySelector('[role=alert]')?.textContent).toContain('已确认永久删除 1 本');
  expect(done).not.toHaveBeenCalled();
});

it('does not continue a bulk action after reconnecting to another cloud visit', async () => {
  const books = ['book', 'b'].map(bookKey => ({ ...sample, bookKey, deleteHlc: '甲'.repeat(760_000) }));
  send.mockImplementationOnce(async () => {
    endCloudVisit();
    return Response.json({ versions: { book: 'new' }, skipped: 0 });
  });
  const confirm = await render({ action: 'trash', books });
  await act(async () => confirm.click());
  expect(send).toHaveBeenCalledOnce();
  expect(receipt).toBeUndefined();
});

it('sends full details above 8 MiB and distinguishes old limits from upstream errors', async () => {
  const description = '字'.repeat(2_000_000) + '尾标';
  const coverJpeg = 'x'.repeat(2_500_000);
  send.mockResolvedValueOnce(Response.json(sample));
  await patchDetails(sample, { description, coverJpeg });
  expect(send).toHaveBeenCalledOnce();
  expect(JSON.parse(send.mock.calls[0][1].body)).toEqual({ metaHlc: sample.metaHlc, description, coverJpeg });
  send.mockResolvedValueOnce(Response.json({ error: 'file_too_large' }, { status: 413 }));
  const refused = await patchDetails(sample, { rating: 4 }).catch(shelfError);
  expect(refused).toContain('书籍详情');
  expect(refused).not.toContain('GiB');
  expect(refused).not.toContain('8 MiB');
  send.mockResolvedValueOnce(Response.json({ error: 'book_details_too_large' }, { status: 413 }));
  expect(await patchDetails(sample, { rating: 4 }).catch(shelfError)).toContain('8 MiB');
  send.mockResolvedValueOnce(new Response('Request Entity Too Large', { status: 413 }));
  const upstream = await patchDetails(sample, { rating: 4 }).catch(shelfError);
  expect(upstream).toContain('反向代理');
  expect(upstream).not.toContain('8 MiB');
});

import { act } from 'react';
import { createRoot, type Root } from 'react-dom/client';
import { QueryClient, QueryClientProvider } from '@tanstack/react-query';
import { afterEach, beforeEach, expect, it, vi } from 'vitest';
import { PdfOcr } from '../reader/PdfOcr';
import { planProof } from '../reader/pdfProofRun';
import { eligibleChecks, reviewBatch, type ProofContext, type ReviewRow } from '../reader/pdfReview';

vi.mock('../reader/PdfProofSheet', () => ({
  PdfProofSheet: ({ page }: { page: number }) => <span>原页 {page}</span>,
  reliableLineBox: () => true,
}));

const row = (page: number, patch: Partial<ReviewRow> = {}): ReviewRow => ({
  page,
  source: 'ocr:r' + page,
  revision: 'v' + page,
  dirty: false,
  status: 'checked',
  ...patch,
});
const data = (text: string) => ({ lines: [{ text, box: [0, 0, 1, 1] }] });
const rows = new Map<number, ReviewRow>();
const host = document.createElement('main');
let root: Root, client: QueryClient, context: ProofContext;
const requests = vi.fn();
const button = (text: string) =>
  [...document.querySelectorAll('dialog button')].find((node) => node.textContent === text) as
    HTMLButtonElement | undefined;
const click = async (text: string) => {
  const b = button(text);
  expect(b?.disabled, text).toBe(false);
  await act(async () => b!.click());
};
const open = (page: number, direct = true) =>
  act(async () => {
    root.render(
      <QueryClientProvider client={client}>
        <PdfOcr
          key={page}
          {...context}
          reviewOnOpen={direct ? page : undefined}
          readingViewport={{ current: null }}
          visiblePages={[page]}
          askAi={vi.fn()}
          page={page}
          total={20}
          original=""
          allowCopy
          refresh={async () => {}}
          jump={vi.fn()}
        />
      </QueryClientProvider>,
    );
  });
const oldShow = HTMLDialogElement.prototype.showModal;
const oldClose = HTMLDialogElement.prototype.close;
beforeEach(() => {
  vi.stubGlobal('IS_REACT_ACT_ENVIRONMENT', true);
  vi.stubGlobal(
    'ResizeObserver',
    class {
      observe() {}
      disconnect() {}
    },
  );
  HTMLDialogElement.prototype.showModal = function () {
    this.open = true;
  };
  HTMLDialogElement.prototype.close = function () {
    this.open = false;
  };
  document.body.appendChild(host);
  root = createRoot(host);
  client = new QueryClient();
  rows.clear();
  for (const page of [13, 14]) rows.set(page, row(page));
  context = {
    bookKey: 'fixture',
    sha: 'edition',
    id: 'md5',
    edits: new Map(),
    doc: { getPage: async () => ({ getTextContent: async () => ({ items: [] }), getViewport: () => ({}) }) },
    batch: {
      engines: [],
      name: 'rapid',
      machine: {},
      pages: [12, 13, 14, 15, 16].map((page) => ({ page, revision: 'r' + page, empty: page >= 15 })),
      read: vi.fn(async (page: number) => data(page === 12 ? '序' : '第四章')),
    },
  } as unknown as ProofContext;
  vi.stubGlobal('fetch', async (url: string, init: RequestInit) => {
    expect(url).toMatch(/^\/api\/pdf\/fixture\/review(\/\d+)?\?sha=edition$/);
    if (init.method === 'GET') return Response.json({ items: [...rows.values()] });
    const body = JSON.parse(String(init.body));
    requests(init.method, body);
    if (init.method === 'PUT') {
      const page = Number(url.split('?')[0].split('/').pop());
      const next = row(page, { ...body, revision: 'draft', status: 'draft', dirty: body.text !== body.base });
      rows.set(page, next);
      return Response.json(next);
    }
    for (const ref of body.pages) {
      const previous = rows.get(ref.page);
      if (body.action === 'save') rows.delete(ref.page);
      else
        rows.set(ref.page, {
          status: 'draft',
          dirty: false,
          ...previous,
          ...ref,
          revision: ref.revision + 'x',
          confirmation:
            body.action === 'unconfirm' ? undefined : body.action === 'confirmEmpty' ? 'empty' : 'correct',
        });
    }
    return Response.json({ pages: body.pages.map((item: ReviewRow) => item.page), conflicts: [] });
  });
});
afterEach(() => {
  act(() => root.unmount());
  client.clear();
  host.remove();
  HTMLDialogElement.prototype.showModal = oldShow;
  HTMLDialogElement.prototype.close = oldClose;
  vi.unstubAllGlobals();
  vi.clearAllMocks();
});

it('opens the requested sparse page despite other diffs, confirms and undoes only its metadata', async () => {
  rows.set(18, row(18, { status: 'pending', base: '甲', changes: [{ line: 0, before: '甲', after: '乙' }] }));
  const invalidate = vi.spyOn(client, 'invalidateQueries');
  await open(12);
  expect(document.querySelector('dialog')?.textContent).toContain('原页 12');
  expect(document.querySelector('.pdf-review-state')?.textContent).toContain('文字较少 · 1 字');
  expect(button('保存校正')).toBeUndefined();
  await click('确认本页无误');
  expect(requests).toHaveBeenLastCalledWith('POST', {
    action: 'confirm',
    pages: [{ page: 12, revision: '', source: 'ocr:r12' }],
  });
  expect(invalidate).toHaveBeenCalledWith({ queryKey: ['searchStatus'] });
  expect(document.querySelector('.pdf-review-state')?.textContent).toContain('已人工确认无误');
  await click('撤销本页确认');
  expect(requests).toHaveBeenLastCalledWith('POST', {
    action: 'unconfirm',
    pages: [{ page: 12, revision: 'x', source: 'ocr:r12' }],
  });
  expect(rows.get(18)?.status).toBe('pending');
  expect(rows.get(13)?.confirmation).toBeUndefined();
});

it('keeps AI findings distinct, batches unchanged versions only, and offers individual undo after reopening', async () => {
  await open(13);
  expect(document.querySelector('.pdf-review-state')?.textContent).toContain('尚未人工确认');
  expect(requests).not.toHaveBeenCalled();
  await click('确认无差异页（2）');
  expect(requests).toHaveBeenCalledWith('POST', {
    action: 'confirmChecked',
    pages: [
      { page: 13, revision: 'v13', source: 'ocr:r13' },
      { page: 14, revision: 'v14', source: 'ocr:r14' },
    ],
  });
  expect(context.batch.read).toHaveBeenCalledTimes(1);
  await open(14);
  await click('撤销本页确认');
  expect(rows.get(13)?.confirmation).toBe('correct');
  expect(rows.get(14)?.status).toBe('checked');
  expect(button('确认无差异页（1）')).toBeDefined();
});

it('allows a separate human confirmation after rejecting every suggestion, then keeps the rejection on undo', async () => {
  rows.set(
    12,
    row(12, {
      status: 'reviewed',
      base: '序',
      text: '序',
      changes: [{ line: 0, before: '序', after: '序言', choice: 'reject' }],
    }),
  );
  await open(12, false);
  const review = [...host.querySelectorAll('button')].find((item) => item.textContent === '对照校正')!;
  await act(async () => review.click());
  expect(button('不采纳')?.getAttribute('aria-pressed')).toBe('true');
  await click('确认本页无误');
  expect(button('不采纳')).toBeUndefined();
  expect(document.querySelector('.pdf-review-current')?.textContent).toBe('序');
  await click('撤销本页确认');
  expect(button('不采纳')?.getAttribute('aria-pressed')).toBe('true');
});

it('distinguishes no body from a missing character and uses the existing draft and save flow', async () => {
  await open(16);
  await click('确认本页无正文');
  expect(requests).toHaveBeenLastCalledWith('POST', {
    action: 'confirmEmpty',
    pages: [{ page: 16, revision: '', source: 'native' }],
  });
  expect(document.querySelector('.pdf-review-state')?.textContent).toContain('已人工确认无正文');
  await open(15);
  expect(document.querySelector('dialog textarea')?.getAttribute('placeholder')).toBe('可直接补录本页文字');
  await act(async () => {
    const input = document.querySelector<HTMLTextAreaElement>('dialog textarea')!;
    Object.getOwnPropertyDescriptor(HTMLTextAreaElement.prototype, 'value')!.set!.call(input, '一');
    input.dispatchEvent(new Event('input', { bubbles: true }));
  });
  expect(button('确认本页无正文')).toBeUndefined();
  expect(button('确认本页无误')).toBeUndefined();
  await click('保存校正（1 页）');
  expect(requests).toHaveBeenCalledWith(
    'PUT',
    expect.objectContaining({ source: 'native', text: '一', base: '' }),
  );
  expect(requests).toHaveBeenLastCalledWith('POST', {
    action: 'save',
    pages: [{ page: 15, revision: 'draft', source: 'native' }],
  });
  expect(rows.get(16)?.confirmation).toBe('empty');
});

it('filters stale, dirty, unresolved, checked corrections and prior confirmations before any request', async () => {
  context.edits.set(9, { revision: 'x', hasConflict: true } as never);
  const candidates = [
    row(7, { source: 'native', dirty: true }),
    row(8, { source: 'native', status: 'pending' }),
    row(9, { source: 'edit:x' }),
    row(10, { source: 'native', confirmation: 'correct' }),
    row(11, { source: 'native', status: 'checking' }),
    row(12, { source: 'ocr:stale' }),
    row(13),
    row(14, { changes: [{ line: 0, before: '甲', after: '乙' }] }),
    row(15, { source: 'native' }),
  ];
  expect(eligibleChecks(context, candidates).map((item) => item.page)).toEqual([13, 15]);
  const plan = await planProof(
    context,
    new Map(candidates.map((r) => [r.page, r])),
    [10],
    false,
    () => true,
    () => {},
  );
  expect(plan.skipped).toEqual([10]);
  expect(context.batch.read).not.toHaveBeenCalled();
  expect(requests).not.toHaveBeenCalled();
});

it('uses bounded receipts without sending page bodies or line geometry', async () => {
  const refs = Array.from({ length: 129 }, (_, i) => row(i + 1, { base: '原文', text: '原文' }));
  const receipt = await reviewBatch(context, 'confirmChecked', refs);
  expect(requests.mock.calls.map(([, body]) => body.pages.length)).toEqual([64, 64, 1]);
  expect(JSON.stringify(requests.mock.calls)).not.toContain('原文');
  expect(receipt.pages).toHaveLength(129);
});

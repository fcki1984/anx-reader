import { afterEach, expect, it, vi } from 'vitest';
import { ApiError } from '../api/client';
import { planProof } from '../reader/pdfProofRun';
import { ReviewQueue } from '../reader/pdfReviewQueue';
import { pushDraft, reviewSnapshot, type ProofContext, type ReviewRow } from '../reader/pdfReview';

vi.mock('../reader/pdfReview', async (original) => ({
  ...(await original<typeof import('../reader/pdfReview')>()),
  reviewSnapshot: vi.fn(),
  pushDraft: vi.fn(),
  legacyDraft: () => false,
}));

const first = (page: number): ReviewRow => ({
  page,
  revision: '',
  status: 'draft',
  dirty: true,
  source: 'native',
  base: '原文',
  text: '修改' + page,
});
const queue = async () => {
  const local = new ReviewQueue({} as ProofContext);
  vi.mocked(reviewSnapshot).mockResolvedValue(new Map());
  await local.load();
  return local;
};
afterEach(() => {
  vi.clearAllMocks();
  vi.useRealTimers();
});

it('waits for the first page draft receipt before sending newer typing', async () => {
  const drafts = await queue();
  let finish!: (value: ReviewRow) => void;
  vi.mocked(pushDraft)
    .mockImplementationOnce(
      () =>
        new Promise((resolve) => {
          finish = resolve;
        }),
    )
    .mockImplementationOnce(async (_, row) => ({ ...row, revision: '2' }));
  drafts.edit(first(1));
  const result = drafts.flush();
  drafts.edit({ ...first(1), text: '修改完成' });
  finish({ ...first(1), revision: '1' });
  expect(await result).toBe(true);
  expect(vi.mocked(pushDraft).mock.calls[1][1]).toMatchObject({ text: '修改完成', revision: '1' });
  expect(drafts.get().rows.get(1)).toMatchObject({ text: '修改完成', revision: '2' });
  expect(drafts.get().waiting).toBe(false);
  drafts.close();
});

it('keeps the conflicting page visible and lets other pages reach the cloud', async () => {
  vi.useFakeTimers();
  const drafts = await queue();
  const sent: number[] = [];
  vi.mocked(pushDraft).mockImplementation(async (_, row) => {
    sent.push(row.page);
    if (row.page === 2) throw new ApiError(409, 'changed_review', '请核对云端版本。');
    return { ...row, revision: 'ok' };
  });
  for (const n of [1, 2, 3]) drafts.edit(first(n));
  expect(await drafts.flush()).toBe(false);
  expect(sent).toEqual([1, 2, 3]);
  expect(drafts.get().unconfirmed).toEqual([2]);
  expect(drafts.get().rows.get(2)?.text).toBe('修改2');
  expect(drafts.get().rows.get(3)?.revision).toBe('ok');
  expect(await drafts.load()).toBe(false);
  drafts.edit(first(4));
  await vi.advanceTimersByTimeAsync(250);
  expect(sent).toEqual([1, 2, 3, 4]);
  expect(drafts.get().rows.get(4)?.revision).toBe('ok');
  expect(drafts.get().error).toMatch(/核对云端/);
  vi.mocked(reviewSnapshot).mockResolvedValue(
    new Map([1, 2, 3, 4].map((page) => [page, { ...first(page), revision: 'known' }])),
  );
  expect(await drafts.load(true)).toBe(true);
  expect(drafts.get().unconfirmed).toEqual([]);
  expect(drafts.get().error).toBe('');
  drafts.close();
});

it('does not send later drafts after a connection error or claim a receipt never returned', async () => {
  const drafts = await queue();
  vi.mocked(pushDraft).mockRejectedValue(new TypeError('network'));
  drafts.edit(first(1));
  drafts.edit(first(2));
  expect(await drafts.flush()).toBe(false);
  expect(pushDraft).toHaveBeenCalledTimes(1);
  expect(drafts.get().unconfirmed).toEqual([1, 2]);
  expect(drafts.get().error).toMatch(/没有确认/);
  drafts.close();
  expect(await drafts.flush()).toBe(false);
});

it('preflights 300 machine pages by revision, without fetching their bodies, retrying paid attempts or reading the PDF', async () => {
  const read = vi.fn();
  const pages = Array.from({ length: 300 }, (_, i) => i + 1);
  const context = {
    edits: new Map(),
    batch: { read, pages: pages.map((page) => ({ page, revision: 'version' + page })) },
  } as unknown as ProofContext;
  const rows = new Map<number, ReviewRow>([
    [1, { ...first(1), dirty: false, source: 'ocr:version1', status: 'checking' }],
    [2, { ...first(2), dirty: false, source: 'ocr:version2', status: 'failed' }],
    [3, { ...first(3), dirty: false, source: 'ocr:version3', status: 'checked' }],
    [4, { ...first(4), source: 'ocr:version4' }],
    [5, { ...first(5), dirty: false, source: 'ocr:version5', status: 'pending' }],
  ]);
  const plan = await planProof(
    context,
    rows,
    pages,
    false,
    () => true,
    () => {},
  );
  expect(plan.tasks).toHaveLength(295);
  expect(plan.skipped).toEqual([1, 2, 3, 4, 5]);
  expect(plan.tasks[0]).toEqual({ page: 6, revision: '', input: { source: 'ocr:version6' } });
  const retry = await planProof(
    context,
    rows,
    [2],
    true,
    () => true,
    () => {},
  );
  expect(retry.retries).toEqual([2]);
  expect(read).not.toHaveBeenCalled();
});

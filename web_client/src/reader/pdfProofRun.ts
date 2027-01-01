import { ApiError } from '../api/client';
import type { ReviewQueue } from './pdfReviewQueue';
import { legacyDraft, proofInput, type ProofContext, type ProofInput, type ReviewRow } from './pdfReview';
import { formatPages } from './pdfOcrBatch';
import { requestOcr, type Engine } from './pdfOcrEngines';

export type ProofPlan = {
  tasks: { page: number; input: ProofInput; revision: string }[];
  skipped: number[];
  empty: number[];
  unreadable: number[];
  retries: number[];
};
export async function planProof(
  context: ProofContext,
  rows: Map<number, ReviewRow>,
  pages: number[],
  single: boolean,
  active: () => boolean,
  report: (text: string) => void,
): Promise<ProofPlan> {
  const plan: ProofPlan = { tasks: [], skipped: [], empty: [], unreadable: [], retries: [] };
  const known = new Map(context.batch.pages?.map((item) => [item.page, item]));
  for (const [index, page] of pages.entries()) {
    if (!active()) break;
    const saved = context.edits.get(page);
    const old = rows.get(page);
    const machine = known.get(page);
    const token = saved
      ? 'edit:' + saved.revision
      : machine && !machine.partial && !machine.empty
        ? 'ocr:' + machine.revision
        : 'native';
    if (
      legacyDraft(context, page) ||
      saved?.hasConflict ||
      saved?.data.partial ||
      old?.dirty ||
      (old?.source === token && old.confirmation) ||
      old?.status === 'pending' ||
      (!single && (saved || (old?.source === token && old.status !== 'draft')))
    ) {
      plan.skipped.push(page);
      continue;
    }
    if (index % 5 === 0) report('核对文字 · ' + (index + 1) + ' / ' + pages.length);
    try {
      let input: ProofInput = { source: token };
      if (token === 'native') {
        const original = await proofInput(context, page);
        if (!original) {
          plan.skipped.push(page);
          continue;
        }
        if (!original.base.trim()) {
          plan.empty.push(page);
          continue;
        }
        input = { source: original.source, base: original.base, boxes: original.boxes };
      }
      if (old?.status === 'failed' || old?.status === 'checking') plan.retries.push(page);
      plan.tasks.push({ page, input, revision: old?.revision ?? '' });
    } catch {
      if (!active()) break;
      plan.unreadable.push(page);
    }
  }
  return plan;
}

export const rangeSummary = (pages: number[]) => {
  const text = formatPages(pages);
  return text.length > 110 ? text.slice(0, 108) + '…' : text;
};
export function planSummary(plan: ProofPlan) {
  return [
    plan.empty.length ? '第 ' + rangeSummary(plan.empty) + ' 页待识别' : '',
    plan.skipped.length ? '跳过已校对或受保护的 ' + plan.skipped.length + ' 页' : '',
    plan.unreadable.length ? '第 ' + rangeSummary(plan.unreadable) + ' 页未能读取' : '',
  ]
    .filter(Boolean)
    .join('。');
}

export async function runProof(
  context: ProofContext,
  queue: ReviewQueue,
  engine: Engine,
  pages: number[],
  single: boolean,
  active: () => boolean,
  report: (text: string) => void,
  onQueue?: (queued: boolean) => void,
) {
  const plan = await planProof(context, queue.get().rows, pages, single, active, report);
  const { tasks } = plan;
  const summary = planSummary(plan);
  if (!active()) return '已暂停。尚未发送页面。';
  if (!tasks.length) return '没有可发送的页面。' + summary;
  if (
    !window.confirm(
      '将向 ' +
        engine.label +
        ' 逐页发送第 ' +
        rangeSummary(tasks.map((item) => item.page)) +
        ' 页的 PDF 原页图像和当前文字，共 ' +
        tasks.length +
        ' 页，可能产生费用。' +
        (summary ? '\n' + summary + '。' : '') +
        (plan.retries.length ? '\n上次请求可能已计费，本次将再次发送。' : '') +
        '\n校对结果只作建议。继续吗？',
    )
  )
    return '已取消，未发送页面。';
  let checked = 0,
    diffs = 0;
  const failed: number[] = [];
  const reasons = new Set<string>();
  for (const [index, { page, input, revision }] of tasks.entries()) {
    if (!active()) break;
    const progress = 'AI 校对第 ' + page + ' 页 · ' + (index + 1) + ' / ' + tasks.length;
    report(progress);
    try {
      const answer = await requestOcr<ReviewRow>(
        context.bookKey,
        page,
        {
          sha: context.sha,
          engine: engine.name,
          scope: engine.scope,
          proofPage: { ...input, revision, single },
        },
        {
          active,
          report: (ahead) => {
            onQueue?.(ahead !== null);
            report(progress + (ahead === null ? '' : ' · 排队中，前方 ' + ahead + ' 页'));
          },
        },
      );
      if (!queue.live()) break;
      if (
        answer.page !== page ||
        answer.source !== input.source ||
        !['checked', 'pending'].includes(answer.status)
      )
        throw Error('未收到本页校对结果，请核对云端记录。');
      queue.receive(answer);
      if (answer.status === 'pending') diffs++;
      else checked++;
    } catch (error) {
      if (!(error instanceof ApiError) || error.status !== 422) throw error;
      failed.push(page);
      reasons.add(error.message);
    } finally {
      onQueue?.(false);
    }
  }
  return [
    (active() ? '' : '已暂停。') + '未发现差异 ' + checked + ' 页，发现差异 ' + diffs + ' 页。',
    failed.length ? '第 ' + rangeSummary(failed) + ' 页未能可靠核对。可单独重试。' : '',
    ...reasons,
    summary,
  ]
    .filter(Boolean)
    .join(' ');
}

import { type RefObject, useEffect, useLayoutEffect, useMemo, useRef, useState } from 'react';
import { createPortal } from 'react-dom';
import { useQueryClient } from '@tanstack/react-query';
import { ChevronLeft, ChevronRight, X } from 'lucide-react';
import { PdfProofSheet, reliableLineBox } from './PdfProofSheet';
import { PdfPageRange, type PdfPageRangeMode } from './PdfOcrControls';
import { ProofDiff } from './PdfOcrRegion';
import { parsePages } from './pdfOcrBatch';
import {
  discardReview,
  eligibleChecks,
  patchLine,
  proofInput,
  reviewBatch,
  sourceName,
  type ConfirmationAction,
  type ProofContext,
  type ReviewRow,
  type Suggestion,
} from './pdfReview';
import { useReviewQueue } from './pdfReviewQueue';
import { rangeSummary, runProof } from './pdfProofRun';

type Props = {
  context: ProofContext;
  readingViewport: RefObject<HTMLDivElement | null>;
  readingPage: number;
  initial: number;
  focusInitial?: boolean;
  total: number;
  allowCopy: boolean;
  refresh: () => Promise<unknown>;
  onClose: (recognizePage?: number) => void;
};
type Input = Awaited<ReturnType<typeof proofInput>>;
type Position = { page: number; line: number };
type ReviewLine = Position & { row: ReviewRow; value: string; change?: Suggestion };
const pending = (row: ReviewRow) => row.changes?.some((change) => !change.choice);
function pageStatus(row: ReviewRow) {
  if (row.confirmation) return row.confirmation === 'empty' ? '已人工确认无正文' : '已人工确认无误';
  if (row.dirty) return '本页有修改，保存校正后需更新索引。';
  if (row.status === 'checked') return 'AI 未发现差异，尚未人工确认。';
  if (row.status === 'checking') return 'AI 校对结果待确认';
  if (row.status === 'failed') return row.changes?.length
    ? '本次校对未完成，下方保留上次处理的建议。'
    : '本次校对未完成，请对照原页或单独重试。';
  if (pending(row)) return '本页有待处理的差异';
  if (!row.base?.trim()) return '未检出文字。对照原页，可直接补录或确认无正文。';
  let count = 0;
  for (const _ of row.base.matchAll(/[\p{L}\p{N}]/gu)) if (++count >= 10) return '待核对';
  return count ? '文字较少 · ' + count + ' 字，待核对' : '仅含符号，待核对';
}
const feedback = (error: unknown) =>
  error instanceof Error && !(error instanceof TypeError)
    ? error.message
    : '云端没有确认结果，请重新读取后核对。';

function Editor({
  value,
  label,
  onChange,
  onFinish,
  block = false,
}: {
  value: string;
  label: string;
  onChange: (text: string) => void;
  onFinish: () => void;
  block?: boolean;
}) {
  const ref = useRef<HTMLTextAreaElement>(null);
  useLayoutEffect(() => {
    const input = ref.current;
    if (input && !block) {
      input.style.height = 'auto';
      input.style.height = input.scrollHeight + 3 + 'px';
    }
  }, [value, block]);
  return (
    <textarea
      autoFocus
      ref={ref}
      aria-label={label}
      rows={block ? 14 : 1}
      value={value}
      onBlur={block ? undefined : onFinish}
      onKeyDown={(e) => {
        if (e.key === 'Escape' && !e.nativeEvent.isComposing) {
          e.preventDefault();
          e.stopPropagation();
          onFinish();
        }
      }}
      onChange={(e) => onChange(block ? e.target.value : e.target.value.replace(/[\n\r]+/g, ' '))}
    />
  );
}

export function PdfReviewDialog({
  context,
  readingViewport,
  readingPage,
  initial,
  focusInitial,
  total,
  allowCopy,
  refresh,
  onClose,
}: Props) {
  const queryClient = useQueryClient();
  const dialog = useRef<HTMLDialogElement>(null);
  const list = useRef<HTMLDivElement>(null);
  const { queue, rows, ready, waiting, error, unconfirmed } = useReviewQueue(context);
  const keepLine = useRef(false);
  // Programmatic focus and a shorter list can also fire scroll events.
  // Don't select a different row until a reader actually scrolls the list.
  const followScroll = useRef(false);
  const [position, setPosition] = useState<Position>({ page: initial, line: 0 });
  const { page, line } = position;
  const [entry, setEntry] = useState<{ page: number; value: Input; error?: string }>();
  const [editing, setEditing] = useState('');
  const [mode, setMode] = useState<PdfPageRangeMode>('page');
  const [range, setRange] = useState(String(initial));
  const [showPlan, setShowPlan] = useState(false);
  const [filter, setFilter] = useState<boolean | undefined>(focusInitial ? false : undefined);
  const [message, setMessage] = useState('');
  const [operation, setOperation] = useState('');
  const [queued, setQueued] = useState(false);
  const [limit, setLimit] = useState(60);
  const stop = useRef(false);
  const active = useRef('');
  const last = useRef(context);
  last.current = context;
  const vision = context.batch.engines.find((e) => e.name === 'vision');
  const reading = context.edits.get(page);
  const machineRevision = context.batch.pages?.find((row) => row.page === page)?.revision;
  const busy = !!operation;
  const ordered = useMemo(() => [...rows.values()].sort((a, b) => a.page - b.page), [rows]);
  const dirty = ordered.filter((row) => row.dirty);
  const open = ordered.filter(pending);
  const count = open.reduce((n, row) => n + (row.changes?.filter((c) => !c.choice).length ?? 0), 0);
  const failed = ordered
    .filter((row) => !row.confirmation && (row.status === 'failed' || row.status === 'checking'))
    .map((row) => row.page);
  const confirmed = ordered.filter((row) => row.confirmation).length;
  const checked = useMemo(
    () => eligibleChecks(context, ordered),
    [ordered, context.batch.pages, context.edits, context.bookKey, context.sha],
  );
  const diffs = useMemo(
    () =>
      ordered.flatMap((row) => {
        if (row.confirmation) return [];
        const values = (row.text ?? row.base ?? '').split('\n');
        return (row.changes ?? []).map((change) => ({
          row,
          page: row.page,
          line: change.line,
          value: values[change.line],
          change,
        }));
      }),
    [ordered],
  );
  const initialDiffs = !rows.get(initial)?.confirmation && !!rows.get(initial)?.changes?.length;
  const onlyDiffs = !!diffs.length && (filter ?? initialDiffs);
  const source = entry?.page === page ? entry.value : undefined;
  const original = rows.get(page);
  const stale =
    !!source &&
    !!original &&
    (original.dirty || original.status === 'pending') &&
    (original.source !== source.source || (original.base != null && original.base !== source.base));
  const current: ReviewRow | undefined =
    source && !stale
      ? {
          page,
          revision: original?.revision ?? '',
          status: 'draft',
          dirty: false,
          ...(original?.source === source.source ? original : undefined),
          source: source.source,
          base: source.base,
          boxes: source.boxes,
        }
      : undefined;
  const text = current?.text ?? source?.base ?? '';
  const blank = current && !onlyDiffs && !current.base?.trim() && !current.changes?.length;
  const canConfirm =
    current &&
    (!onlyDiffs || !!current.changes?.length) &&
    !current.dirty &&
    !pending(current) &&
    current.status !== 'checking';
  const values = text.split('\n');
  const mapped = values.length === source?.geometry.lines.length;
  const suggestions = new Map(current?.confirmation ? [] : current?.changes?.map((s) => [s.line, s]));
  const entries: ReviewLine[] = onlyDiffs
    ? diffs.slice(0, limit)
    : current
      ? values
          .slice(0, limit)
          .map((value, index) => ({ row: current, value, line: index, page, change: suggestions.get(index) }))
      : [];
  const pages =
    mode === 'page'
      ? [page]
      : mode === 'range'
        ? parsePages(range, total)
        : Array.from({ length: total }, (_, i) => i + 1);

  useLayoutEffect(() => {
    const node = dialog.current!;
    // A taller viewport (rotation, closing the keyboard) can clamp the
    // reader's scroll offset even while the modal covers it. Anchor to the
    // original page, since other pages may reflow above it in scroll mode.
    const reader = readingViewport.current;
    const slot = reader?.querySelector<HTMLElement>('[data-pdf-slot="' + readingPage + '"]');
    const left = reader?.scrollLeft ?? 0;
    const top = reader?.scrollTop ?? 0;
    const paperTop =
      slot && reader ? slot.getBoundingClientRect().top - reader.getBoundingClientRect().top : 0;
    const height = slot?.clientHeight ?? 0;
    node.showModal();
    const fit = () => {
      const viewport = window.visualViewport;
      if (viewport) {
        node.style.setProperty('--review-height', viewport.height + 'px');
        node.style.setProperty('--review-top', viewport.offsetTop + 'px');
      }
    };
    fit();
    window.visualViewport?.addEventListener('resize', fit);
    window.visualViewport?.addEventListener('scroll', fit);
    return () => {
      node.close();
      if (reader?.isConnected && slot?.isConnected) {
        const before = slot.getBoundingClientRect().top - reader.getBoundingClientRect().top;
        const ratio = height > 0 && paperTop < 0 ? slot.clientHeight / height : 1;
        const restored = reader.scrollTop + before - paperTop * ratio;
        reader.scrollTo({ left, top: height ? restored : top, behavior: 'instant' });
      }
      window.visualViewport?.removeEventListener('resize', fit);
      window.visualViewport?.removeEventListener('scroll', fit);
    };
  }, []);
  useEffect(() => {
    let live = true;
    setEntry(undefined);
    void proofInput(last.current, page)
      .then((value) => {
        if (live) setEntry({ page, value });
      })
      .catch(() => {
        if (live) setEntry({ page, value: undefined, error: '无法读取本页，请刷新核对。' });
      });
    return () => {
      live = false;
    };
  }, [page, reading?.revision, machineRevision, context.doc]);
  useEffect(() => {
    if (ready && filter === undefined && initialDiffs && diffs.length && !busy) {
      setFilter(true);
      keepLine.current = true;
      setPosition({ page: diffs[0].page, line: diffs[0].line });
    }
  }, [ready, filter, initialDiffs, diffs, busy]);
  // Position changes caused by actual scrolling should follow the list.
  // A resize (including the soft keyboard) should instead follow the reader's
  // selected line. Keep this scroll local to the list, never the book beneath.
  function revealLine() {
    const node = list.current;
    const target = node?.querySelector<HTMLElement>('[data-selected=true]');
    if (!node || !target) return;
    keepLine.current = false;
    const rect = node.getBoundingClientRect();
    const item = (target.querySelector('textarea') ?? target).getBoundingClientRect();
    if (item.top < rect.top || item.bottom > rect.bottom) {
      node.scrollTop += item.top - rect.top - Math.max(0, (rect.height - item.height) / 2);
      followScroll.current = false;
    }
  }
  useLayoutEffect(() => {
    const observer = new ResizeObserver(() => {
      followScroll.current = false;
      revealLine();
    });
    observer.observe(list.current!);
    return () => observer.disconnect();
  }, []);
  useLayoutEffect(() => {
    if (keepLine.current || editing) revealLine();
    if (ready && entry?.page === page && !onlyDiffs && !current) keepLine.current = false;
  }, [entry, editing, position, onlyDiffs, ready]);
  function go(p: number, index = 0, all = true) {
    if (p < 1 || p > total || !Number.isInteger(p)) return;
    if (p !== page && !active.current) setMessage('');
    followScroll.current = false;
    if (all) setFilter(false);
    setEditing('');
    setLimit(Math.max(60, index + 1));
    setPosition({ page: p, line: index });
    keepLine.current = true;
  }
  async function close(recognizePage?: number) {
    if (active.current && active.current !== 'proof') return;
    stop.current = true;
    if (await queue.flush()) {
      if (queue.live()) onClose(recognizePage);
    } else if (
      queue.live() &&
      window.confirm('有草稿尚未得到云端确认。退出会丢失这些未确认的修改。仍要退出吗？')
    )
      onClose(recognizePage);
  }
  async function reload(discard = false) {
    if (
      discard &&
      waiting &&
      !window.confirm(
        '放弃第 ' +
          rangeSummary(unconfirmed) +
          ' 页未获确认的修改，重新读取云端版本？其他已确认的草稿会保留。',
      )
    )
      return;
    if (await queue.load(discard)) await refresh();
  }
  async function act(name: string, fn: () => Promise<void>) {
    if (active.current || !ready || !queue.live()) return;
    stop.current = false;
    followScroll.current = false;
    active.current = name;
    setOperation(name === 'proof' ? '核对页面…' : '正在核对云端版本…');
    setMessage('');
    setEditing('');
    try {
      if (!(await queue.flush())) return;
      if (queue.live()) await fn();
    } catch (cause) {
      if (queue.live()) {
        if (name === 'proof' && stop.current) setShowPlan(true);
        setMessage(feedback(cause));
      }
    } finally {
      if (queue.live()) {
        if (name === 'save' || name === 'confirmation')
          void queryClient.invalidateQueries({ queryKey: ['searchStatus'] });
        if (!queue.get().waiting)
          await reload().catch(() => {
            setMessage('未能重新读取云端版本，请核对后继续。');
          });
        active.current = '';
        setOperation('');
      }
    }
  }
  function confirmPages(action: ConfirmationAction, refs: ReviewRow[]) {
    void act('confirmation', async () => {
      const result = await reviewBatch(context, action, refs, queue.live);
      if (!queue.live()) return;
      const done = result.pages.length
        ? action === 'unconfirm'
          ? '已撤销第 ' + result.pages[0] + ' 页的人工确认，原文字保留。'
          : '已人工确认第 ' + rangeSummary(result.pages) + ' 页。'
        : '';
      setMessage(
        done +
          (result.conflicts.length
            ? '第 ' + rangeSummary(result.conflicts) + ' 页的文字或校对记录已变更，请重新核对。'
            : ''),
      );
      if (result.conflicts.length) go(result.conflicts[0]);
      else if (onlyDiffs && action === 'confirm') go(page);
    });
  }
  function apply(action: 'accept' | 'save') {
    void act(action, async () => {
      const refs = [...queue.get().rows.values()].filter((r) => (action === 'accept' ? pending(r) : r.dirty));
      if (!refs.length) return;
      const result = await reviewBatch(context, action, refs, queue.live);
      if (!queue.live()) return;
      setMessage(
        (action === 'save'
          ? '已保存 ' + result.pages.length + ' 页校正。'
          : '已采纳 ' + result.pages.length + ' 页的待处理建议，仍为草稿。') +
          (result.conflicts.length
            ? '第 ' + rangeSummary(result.conflicts) + ' 页有更新或内容为空，请核对。'
            : ''),
      );
      if (result.conflicts.length) go(result.conflicts[0]);
    });
  }
  function proof(retry = false) {
    if (!vision || (!retry && !pages.length)) return;
    void act('proof', async () => {
      if (!(await queue.load()) || !queue.live()) return;
      setShowPlan(false);
      const result = await runProof(
        context,
        queue,
        vision,
        retry ? [page] : pages,
        retry || mode === 'page',
        () => !stop.current && queue.live(),
        setOperation,
        setQueued,
      );
      if (!queue.live()) return;
      setMessage(result);
      if (stop.current) {
        setShowPlan(true);
        return;
      }
      const first = [...queue.get().rows.values()].sort((a, b) => a.page - b.page).find(pending);
      if (first) {
        const index = first.changes!.find((c) => !c.choice)!.line;
        const start = [...queue.get().rows.values()]
          .filter((r) => r.page < first.page)
          .reduce((n, r) => n + (r.changes?.length ?? 0), 0);
        setFilter(true);
        go(first.page, index, false);
        setLimit(Math.max(60, start + first.changes!.length));
      }
    });
  }
  function discard() {
    if (!original || !window.confirm('放弃第 ' + page + ' 页的校对草稿和建议？已保存校正和识别文字不变。'))
      return;
    void act('discard', async () => {
      const row = queue.get().rows.get(page);
      if (row) await discardReview(context, row);
      setMessage('已放弃本页草稿和建议。');
    });
  }
  function onScroll() {
    const node = list.current;
    if (!node || editing || keepLine.current) return;
    if (
      node.scrollTop + node.clientHeight >= node.scrollHeight - 240 &&
      limit < (onlyDiffs ? diffs.length : values.length)
    )
      setLimit((v) => v + 60);
    if (!followScroll.current) return;
    const rect = node.getBoundingClientRect();
    const target = document
      .elementFromPoint(rect.left + rect.width / 2, rect.top + Math.min(60, rect.height / 3))
      ?.closest<HTMLElement>('[data-row]');
    if (!target?.dataset.row) return;
    const [p, i] = target.dataset.row.split('-').map(Number);
    if (p !== page || i !== line) setPosition({ page: p, line: i });
  }

  return createPortal(
    <dialog
      data-pdf-review=""
      className="pdf-review"
      aria-label="对照校正"
      ref={dialog}
      onCancel={(e) => {
        e.preventDefault();
        void close();
      }}
      onCopy={(e) => {
        if (!allowCopy) e.preventDefault();
      }}
      onCut={(e) => {
        if (!allowCopy) e.preventDefault();
      }}
      onWheel={(e) => e.stopPropagation()}
      onClick={(e) => e.stopPropagation()}
    >
      <header>
        <strong>对照校正</strong>
        <div className="pdf-review-pager">
          <button aria-label="校对上一页" disabled={page <= 1} onClick={() => go(page - 1)}>
            <ChevronLeft size={18} />
          </button>
          <input
            key={page}
            type="number"
            aria-label="校对页码"
            min={1}
            max={total}
            defaultValue={page}
            onBlur={(e) => {
              const p = e.currentTarget.valueAsNumber;
              e.currentTarget.value = String(page);
              if (p !== page) go(p);
            }}
            onKeyDown={(e) => {
              if (e.key === 'Enter') e.currentTarget.blur();
            }}
          />
          <span>/ {total}</span>
          <button aria-label="校对下一页" disabled={page >= total} onClick={() => go(page + 1)}>
            <ChevronRight size={18} />
          </button>
        </div>
        <button
          className="pdf-review-plan"
          aria-expanded={showPlan}
          disabled={busy}
          onClick={() => setShowPlan(!showPlan)}
        >
          AI 校对
        </button>
        <button
          title="返回阅读"
          aria-label="返回阅读"
          disabled={busy && active.current !== 'proof'}
          onClick={() => void close()}
        >
          <X size={20} />
        </button>
      </header>
      <div className="pdf-review-main" data-editing={!!editing}>
        <div className="pdf-review-paper">
          <PdfProofSheet
            doc={context.doc}
            page={page}
            source={mapped && source?.base.trim() ? source.geometry : undefined}
            active={line}
            onSelect={(index) => go(page, index)}
          />
        </div>
        <section className="pdf-review-text" aria-label="校对文字">
          <div className="pdf-review-tools">
            <div className="pdf-review-meta">
              <strong>
                {source?.base.trim() ? sourceName(source.source) : 'PDF 原页'} · {page}
              </strong>
              {diffs.length > 0 && (
                <label>
                  <input
                    type="checkbox"
                    checked={onlyDiffs}
                    onChange={(e) => {
                      const next = e.target.checked;
                      setFilter(next);
                      if (next) go(diffs[0].page, diffs[0].line, false);
                      else go(page, line);
                    }}
                  />{' '}
                  只看差异（{diffs.length}）
                </label>
              )}
              {blank && canConfirm && !current?.confirmation && !reading && (
                <button
                  className="pdf-review-link"
                  disabled={busy || !ready}
                  onClick={() => void close(page)}
                >
                  去第 {page} 页识别
                </button>
              )}
              {current && !blank && !onlyDiffs && !current.confirmation && !current.changes?.length && (
                <button
                  className="pdf-review-link"
                  disabled={busy || !ready || current.status === 'checking'}
                  onClick={() => setEditing((v) => (v === 'whole' ? '' : 'whole'))}
                >
                  {editing === 'whole' ? '逐行查看' : '编辑整页'}
                </button>
              )}
            </div>
            {showPlan && (
              <section className="pdf-review-ai">
                <PdfPageRange
                  page={page}
                  total={total}
                  mode={mode}
                  setMode={setMode}
                  value={range}
                  setValue={setRange}
                  disabled={busy}
                  label="校对范围"
                />
                {vision ? (
                  <>
                    <p>{vision.label} · 确认后发送页面图像和当前文字，按页给出建议。</p>
                    <button
                      className="pdf-review-primary"
                      disabled={busy || !ready || !pages.length || !!context.batch.progress}
                      onClick={() => proof()}
                    >
                      开始 AI 校对
                    </button>
                  </>
                ) : (
                  <p>请在「设置 → 文字识别」中启用支持图像的 AI 服务。</p>
                )}
              </section>
            )}
            {busy && (
              <div className="pdf-review-meta" role="status">
                {operation}
                {active.current === 'proof' && (
                  <button
                    onClick={() => {
                      stop.current = true;
                      setOperation(queued ? '正在取消排队…' : '当前页面完成后暂停');
                    }}
                  >
                    {queued ? '取消排队' : '暂停校对'}
                  </button>
                )}
              </div>
            )}
            {error && (
              <div role="alert">
                {error}
                {waiting && (
                  <>
                    <button onClick={() => go(unconfirmed[0])}>
                      核对未保存的第 {rangeSummary(unconfirmed)} 页
                    </button>
                    <button onClick={() => void queue.flush()}>重试草稿</button>
                  </>
                )}
                <button onClick={() => void reload(true)}>重新读取云端版本</button>
              </div>
            )}
            {message && <p role="status">{message}</p>}
            {current && !onlyDiffs && ready && (
              <p className="pdf-review-state" data-confirmed={!!current.confirmation}>
                {pageStatus(current)}
              </p>
            )}
            {failed.length > 0 && (
              <p>
                <button className="pdf-review-link" onClick={() => go(failed[0])}>
                  第 {rangeSummary(failed)} 页待核对
                </button>
              </p>
            )}
            {original?.status === 'failed' && !original.confirmation && vision && !busy && (
              <button
                className="pdf-review-link"
                disabled={!ready || !!context.batch.progress}
                onClick={() => proof(true)}
              >
                单独重试第 {page} 页校对
              </button>
            )}
            {original?.status === 'checking' && !busy && (
              <p>
                上次请求结果待确认。请先
                <button className="pdf-review-link" onClick={() => void reload()}>
                  重新读取
                </button>
                ，避免重复计费。
              </p>
            )}
            {stale && <div role="alert">本页来源已变更，请核对云端版本。草稿保留在下方。</div>}
            {original &&
              (original.dirty || original.status === 'pending' || original.status === 'checking') && (
                <details key={page} className="pdf-review-discard">
                  <summary>本页校对记录</summary>
                  <button className="pdf-review-link" disabled={busy} onClick={discard}>
                    放弃本页草稿与建议
                  </button>
                </details>
              )}
          </div>
          <div
            className="pdf-review-list"
            ref={list}
            onScroll={onScroll}
            tabIndex={0}
            onWheelCapture={() => {
              followScroll.current = true;
            }}
            onPointerDownCapture={() => {
              followScroll.current = true;
            }}
            onKeyDownCapture={(e) => {
              if (['PageUp', 'PageDown', 'ArrowUp', 'ArrowDown', 'Home', 'End', ' '].includes(e.key))
                followScroll.current = true;
            }}
          >
            {!ready && !error && <p>正在读取云端校对记录…</p>}
            {entry?.page !== page && <p>正在读取 PDF 原页…</p>}
            {entry?.page === page && !entry.value && (
              <p>{entry.error ?? '本页有旧草稿、冲突或历史局部校正，请先在识别面板处理。'}</p>
            )}
            {stale && <pre>{original?.text ?? original?.base}</pre>}
            {!onlyDiffs && source && !mapped && <p>文字行数已变，请对照整页。</p>}
            {!onlyDiffs &&
              mapped &&
              source?.base.trim() &&
              !reliableLineBox(source?.geometry.lines[line]?.box) && (
                <p>本行没有可靠位置，请对照 PDF 原页。</p>
              )}
            {blank && current ? (
              current.confirmation ? null : (
                <textarea
                  key={page}
                  rows={3}
                  aria-label="补录本页文字"
                  placeholder="可直接补录本页文字"
                  disabled={busy || !ready || current.status === 'checking'}
                  value={text}
                  onFocus={() => setEditing('blank')}
                  onBlur={() => setEditing('')}
                  onChange={(e) => {
                    const value = e.currentTarget.value;
                    queue.edit({ ...current, text: value, dirty: value !== current.base });
                  }}
                />
              )
            ) : editing === 'whole' && current ? (
              <Editor
                block
                label="编辑整页文字"
                value={text}
                onFinish={() => setEditing('')}
                onChange={(value) => queue.edit({ ...current, text: value, dirty: value !== current.base })}
              />
            ) : (
              entries.map(({ row, page: p, line: i, value, change }) => {
                const id = p + '-' + i;
                const selected = page === p && line === i;
                const label = '第 ' + p + ' 页 · 第 ' + (i + 1) + ' 行';
                const editable =
                  !busy && ready && !row.confirmation && row.status !== 'checking' && !(stale && p === page);
                const select = () => {
                  followScroll.current = false;
                  setPosition({ page: p, line: i });
                };
                const start = () => {
                  select();
                  setEditing(id);
                };
                return (
                  <article key={id} data-row={id} data-selected={selected} onClick={select}>
                    <div className="pdf-review-meta">
                      <button className="pdf-review-line" aria-label={'对照' + label} onClick={select}>
                        {label}
                      </button>
                      {change && (
                        <span>
                          {change.choice === 'accept'
                            ? '已采纳'
                            : change.choice === 'reject'
                              ? '不采纳'
                              : change.choice === 'manual'
                                ? '手动修改'
                                : '待处理'}
                        </span>
                      )}
                    </div>
                    {change && <ProofDiff before={change.before} after={change.after} />}
                    {editing === id ? (
                      <Editor
                        value={value}
                        label={'修改' + label}
                        onFinish={() => setEditing('')}
                        onChange={(v) => queue.edit(patchLine(row, i, v))}
                      />
                    ) : (
                      (!change ||
                        change.choice === 'manual' ||
                        (change.choice === 'reject' && value !== change.before)) && (
                        <p
                          className="pdf-review-current"
                          onDoubleClick={() => {
                            if (editable) start();
                          }}
                        >
                          {value || '（空行）'}
                        </p>
                      )
                    )}
                    {!row.confirmation && (
                      <div className="pdf-review-actions">
                        {change && (
                          <>
                            <button
                              disabled={!editable}
                              aria-pressed={change.choice === 'accept'}
                              onClick={() => queue.edit(patchLine(row, i, change.after, 'accept'))}
                            >
                              采纳
                            </button>
                            <button
                              disabled={!editable}
                              aria-pressed={change.choice === 'reject'}
                              onClick={() => {
                                queue.edit(
                                  patchLine(
                                    row,
                                    i,
                                    change.manual ?? (change.choice === 'accept' ? change.before : value),
                                    'reject',
                                  ),
                                );
                              }}
                            >
                              不采纳
                            </button>
                          </>
                        )}
                        <button disabled={!editable} onClick={start}>
                          修改
                        </button>
                      </div>
                    )}
                  </article>
                );
              })
            )}
            {entries.length > 0 && limit < (onlyDiffs ? diffs.length : values.length) && (
              <button onClick={() => setLimit((n) => n + 60)}>继续显示</button>
            )}
            {!onlyDiffs && page < total && (
              <button className="pdf-review-link" onClick={() => go(page + 1)}>
                继续校对第 {page + 1} 页
              </button>
            )}
          </div>
        </section>
      </div>
      <footer>
        <span role="status" data-waiting={waiting || !!error}>
          {error
            ? '云端未确认，请核对'
            : waiting
              ? '草稿等待云端确认'
              : !ready
                ? '正在核对'
                : dirty.length
                  ? '草稿已记录'
                  : confirmed
                    ? confirmed + ' 页已人工确认'
                    : '无需改字可直接确认'}
          {dirty.length > 0 && <> · 第 {rangeSummary(dirty.map((row) => row.page))} 页</>}
        </span>
        {count > 0 && (
          <button disabled={busy || !ready || !!error} onClick={() => apply('accept')}>
            采纳待处理建议（{count}）
          </button>
        )}
        {canConfirm && current && (
          <button
            className={current.confirmation || dirty.length ? undefined : 'pdf-review-primary'}
            disabled={busy || !ready || !!error || waiting}
            onClick={() =>
              confirmPages(current.confirmation ? 'unconfirm' : text.trim() ? 'confirm' : 'confirmEmpty', [
                current,
              ])
            }
          >
            {current.confirmation ? '撤销本页确认' : text.trim() ? '确认本页无误' : '确认本页无正文'}
          </button>
        )}
        {dirty.length > 0 && (
          <button
            className="pdf-review-primary"
            disabled={busy || !ready || !!error}
            onClick={() => apply('save')}
          >
            保存校正（{dirty.length} 页）
          </button>
        )}
      </footer>
      {checked.length > 0 && (
        <div className="pdf-review-batch">
          <button className="pdf-review-link" onClick={() => go(checked[0].page)}>
            AI 无差异 · 第 {rangeSummary(checked.map((row) => row.page))} 页
          </button>
          <button
            disabled={busy || !ready || !!error || waiting}
            onClick={() => confirmPages('confirmChecked', checked)}
          >
            确认无差异页（{checked.length}）
          </button>
        </div>
      )}
    </dialog>,
    document.body,
  );
}

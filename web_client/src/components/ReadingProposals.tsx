import { Link } from 'react-router-dom';
import { useRef, useState } from 'react';
import { useQuery, useQueryClient } from '@tanstack/react-query';
import { api, ApiError } from '../api/client';
import { cloudState } from '../api/cloudState';
import { finishMerge, localMemory, mergeReceipt, rejectedMerge, saveLocalMemory, settingsKey, type MemoryItem } from '../api/personalMemory';

interface Props {
  proposals: unknown[];
  grants: readonly string[];
  sessionId: string;
  revision?: number;
  bookKey?: string;
  disabled?: boolean;
  onApplied?: () => void;
}

type State = 'pending' | 'applied' | 'cancelled';
interface Proposal {
  id: string;
  tool: string;
  state: State;
  title: string;
  sessionId: string;
  bookKey?: string;
  before: string;
  after: string;
  shelfBatch?: boolean;
  rule?: { kind: 'chapters' | 'replacements'; id: string; sha: string };
  originals?: {
    kind: 'memories' | 'roles' | 'skills';
    items: Record<string, string>;
  };
}
const tools = [
  'bookshelf_organize',
  'apply_book_tags',
  'create_book_note',
  'chapter_rule',
  'cleanup_rule',
  'manage_chats',
  'personal_memory',
  'companion_catalog',
];
function isProposal(value: unknown): value is Proposal {
  if (!value || typeof value !== 'object') return false;
  const p = value as Proposal;
  return (
    tools.includes(p.tool) &&
    ['pending', 'applied', 'cancelled'].includes(p.state) &&
    [p.id, p.sessionId, p.title, p.after].every((v) => typeof v === 'string' && v.length > 0) &&
    typeof p.before === 'string' &&
    (!p.originals ||
      (['memories', 'skills', 'roles'].includes(p.originals.kind) &&
        !!p.originals.items &&
        typeof p.originals.items === 'object' &&
        !Array.isArray(p.originals.items)))
  );
}

export function ReadingProposals(props: Props) {
  const items = props.proposals.filter(isProposal);
  if (!items.length) return null;
  const pending = items.filter((p) => p.state === 'pending').length;
  return (
    <details className="my-3 min-w-0 rounded-xl border border-[var(--anx-outline-variant)] px-3 py-2 text-sm">
      <summary className="cursor-pointer font-medium">
        {pending ? '待确认的修改（' + pending + '）' : '修改记录'}
      </summary>
      {items.map((item) => (
        <ProposalReview key={item.id} {...props} item={item} />
      ))}
    </details>
  );
}

function ProposalReview({
  item,
  grants,
  sessionId,
  revision,
  bookKey,
  disabled,
  onApplied,
}: Props & { item: Proposal }) {
  const queryClient = useQueryClient();
  const lock = useRef(false);
  const [busy, setBusy] = useState(false);
  const [error, setError] = useState('');
  const [result, setResult] = useState<State>();
  const state = result ?? item.state;
  const match = !!revision && sessionId === item.sessionId && (item.bookKey ?? '') === (bookKey ?? '');
  const granted = grants.includes(item.tool);
  const batch = item.shelfBatch === true &&
    (item.tool === 'bookshelf_organize' || item.tool === 'apply_book_tags');
  const pending = state === 'pending';
  const rule = item.rule;
  const destination =
    match &&
    bookKey &&
    rule &&
    ['chapters', 'replacements'].includes(rule.kind) &&
    /^[a-zA-Z0-9_-]{1,128}$/.test(rule.id) &&
    /^[a-f0-9]{64}$/.test(rule.sha)
      ? '/read/' +
        encodeURIComponent(bookKey) +
        '?' +
        new URLSearchParams({ sha: rule.sha, rule: rule.id, rules: rule.kind })
      : null;
  const original = item.originals;
  const [open, setOpen] = useState(false);
  const prior = useQuery({
    queryKey: ['readingData', original?.kind],
    queryFn: () => api.listReadingData<{ body?: string; text?: string }>(original!.kind),
    enabled: !!original && open && match && pending && granted,
    refetchOnMount: 'always',
  });
  const lines = original
    ? Object.entries(original.items).map(([id, expected]) => {
        const row = prior.data?.items.find((i) => i.id === id && i.revision === expected && !i.hasConflict);
        return row?.data.body ?? row?.data.text;
      })
    : [];
  const valid =
    !original ||
    (open && !!lines.length && lines.every((line) => typeof line === 'string' && line.length > 0));
  const decide = async (next: 'applied' | 'cancelled') => {
    if (lock.current || disabled || !pending || !match || (next === 'applied' && (!granted || !valid)))
      return;
    lock.current = true;
    setBusy(true);
    setError('');
    let receipt: ReturnType<typeof mergeReceipt> | undefined;
    try {
      const scope = settingsKey();
      const items = next === 'applied' && original?.kind === 'memories'
        ? prior.data?.items.filter(row => !!row.revision && row.revision === original.items[row.id]) as MemoryItem[] | undefined
        : undefined;
      receipt = items && items.length > 1 ? mergeReceipt(items, {
        source:'会话合并', session:sessionId, paused:items.some(i=>localMemory(i.id).paused),
      }) : undefined;
      if (next === 'applied') {
        await cloudState.flush();
        if (scope !== settingsKey()) return;
      }
      const response = await api.markProposal(
        sessionId,
        item.id,
        next,
        next === 'applied' ? item.tool : undefined,
        bookKey,
        revision,
      );
      if (!response.ok) throw Error();
      setResult(next);
      if (next === 'applied' && item.tool === 'personal_memory' && scope === settingsKey()) {
        const target = response.memoryTarget;
        try {
          if (target && receipt && response.memoryRevisions) finishMerge(target, receipt, response.memoryRevisions);
          else if (target && !items?.length) saveLocalMemory(target, {session:sessionId, source:'会话建议'});
          else if (!target && items?.length === 1) saveLocalMemory(items[0].id);
          await cloudState.flush();
        } catch { setError('已保存更改，但未能在云库保存来源与合并前的记录。'); }
      }
      if (next === 'applied') {
        const keys =
          item.tool === 'create_book_note'
            ? ['notes', 'bookNotes', 'books']
            : item.tool === 'bookshelf_organize'
              ? ['books', 'groups', 'cabinets']
              : item.tool === 'apply_book_tags'
                ? ['books', 'groups', 'tags']
                : ['readingData'];
        for (const key of keys) void queryClient.invalidateQueries({ queryKey: [key] });
      }
      onApplied?.();
    } catch (err) {
      if (receipt) rejectedMerge(receipt, err);
      setError(
        err instanceof Error && err.message.includes('撤回记录') ? err.message :
        err instanceof ApiError && ['proposal_busy', 'proposal_permission_changed'].includes(err.code) ? err.message :
        err instanceof ApiError && err.status === 409
          ? '提议或原内容已变化，请刷新后核对。'
          : '未能确认结果，请刷新后核对。',
      );
      void queryClient.invalidateQueries({ queryKey: ['aiSessions'] });
    } finally {
      lock.current = false;
      setBusy(false);
    }
  };
  const changes = batch ? (
    <ol aria-label="整批修改明细" className="mt-2 list-decimal space-y-2 pl-5">
      {item.after.split('\n').map((line, index) => (
        <li key={index} className="whitespace-pre-wrap">{line}</li>
      ))}
    </ol>
  ) : (
    <p className="whitespace-pre-wrap">{item.after}</p>
  );
  return (
    <article className="mt-2 min-w-0 space-y-2 border-t border-[var(--anx-outline-variant)] pt-3 [overflow-wrap:anywhere]">
      <strong>{item.title}</strong>
      {!pending ? (
        <div>
          {state === 'applied' ? (destination ? '已保存规则' : '已应用') : '已取消'}
          {state === 'applied' && destination && (
            <Link className="ml-3 text-[var(--anx-primary)] underline" to={destination}>
              {rule?.kind === 'chapters' ? '去书内预览目录' : '去书内查看替换'}
            </Link>
          )}
          {(item.tool === 'bookshelf_organize' || item.tool === 'apply_book_tags') && (
            <details className="mt-1">
              <summary className="cursor-pointer">查看提议明细</summary>
              {item.before && <p className="whitespace-pre-wrap">原来为{item.before}</p>}
              {changes}
            </details>
          )}
        </div>
      ) : (
        <>
          {item.before && (
            <div>
              <span className="opacity-70">原来</span>
              <p className="whitespace-pre-wrap">{item.before}</p>
            </div>
          )}
          {original && match && granted && (
            <div>
              {!open ? (
                <button type="button" className="text-[var(--anx-primary)]" onClick={() => setOpen(true)}>
                  核对原内容
                </button>
              ) : valid ? (
                lines.map((text, i) => (
                  <p key={i} className="whitespace-pre-wrap">
                    {text}
                  </p>
                ))
              ) : (
                <p>{prior.isLoading ? '正在读取…' : '原内容已变化或不可用，无法应用。'}</p>
              )}
            </div>
          )}
          <div className="rounded-lg bg-[var(--anx-surface)] p-2">
            {batch
              ? <p>请核对整份方案。确认后一起生效，任一项过期都不会写入。</p>
              : <span className="opacity-70">拟改为</span>}
            {changes}
          </div>
          {!match ? <p>请回到原会话刷新后核对。</p> : !granted ? <p>该工具未启用。仍可取消提议。</p> : null}
          <div className="flex flex-wrap justify-end gap-2">
            <button
              type="button"
              disabled={busy || disabled || !match}
              onClick={() => void decide('cancelled')}
              className="rounded-lg px-3 py-2 disabled:opacity-50"
            >
              {batch ? '取消整批' : '取消提议'}
            </button>
            <button
              type="button"
              disabled={busy || disabled || !match || !granted || !valid}
              onClick={() => void decide('applied')}
              className="rounded-lg bg-[var(--anx-primary-container)] px-3 py-2 text-[var(--anx-on-primary-container)] disabled:opacity-50"
            >
              {busy ? '处理中…' : batch ? '确认整批应用' : '确认应用'}
            </button>
          </div>
        </>
      )}
      {error && <p role="alert">{error}</p>}
    </article>
  );
}

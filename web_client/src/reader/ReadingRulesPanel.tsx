import { headingMatcher } from '../../../assets/foliate-js/src/heading-matcher.js';
import { onReaderStateChange } from './readerState';
import { cloudState } from '../api/cloudState';
import { useEffect, useRef, useState } from 'react';
import { ArrowDown, ArrowUp } from 'lucide-react';
import { useQuery, useQueryClient } from '@tanstack/react-query';
import { api, libraryStorageKey } from '../api/client';
import type { ReadingDataItem } from '../api/types';
import { ruleEnabled, enableRule, orderedRules, ruleSelectionChanged, saveRuleOrder, swapRules } from './ruleSelection';
import type { DisplayRule } from './replaceNodes';
import { activeDisplayRules, previewEdits, ruleScope } from './displayRules';
import { OutlinePreview } from './OutlinePreview';
import { presets, type ChapterRule, type Outline, type OutlineRow } from './epubOutline';
import type { FoliateBridge } from './foliateBridge';

const field =
  'w-full min-w-0 rounded-xl border border-[var(--anx-outline-variant)] bg-[var(--anx-surface)] px-3 py-2';
const action =
  'rounded-xl bg-[var(--anx-primary-container)] px-3 py-2 text-[var(--anx-on-primary-container)] disabled:opacity-50';
const newId = () =>
  Array.from(crypto.getRandomValues(new Uint8Array(16)), (b) => b.toString(16).padStart(2, '0')).join('');
type Rule = ChapterRule | DisplayRule;
type Draft = ReadingDataItem<Rule>;
type Props = {
  bookKey?: string;
  bridge?: FoliateBridge | null;
  selection?: string;
  replacementsOnly?: boolean;
  outline?: Outline;
  onOutline?: (outline?: Outline) => void;
  // A null book means the rule applies across the library.
  onRefresh?: (book: string | null) => void;
  start?: 'chapters' | 'replacements';
  targetId?: string;
};

export function ReadingRulesPanel({
  bookKey,
  bridge,
  onRefresh,
  selection,
  replacementsOnly,
  outline,
  onOutline,
  start = 'replacements',
  targetId,
}: Props) {
  const [kind, setKind] = useState(start);
  const client = useQueryClient();
  const chapter = kind === 'chapters';
  const query = useQuery({ queryKey: ['readingData', kind], queryFn: () => api.listReadingData<Rule>(kind) });
  const scope = useQuery({
    queryKey: ['ruleScope', bookKey],
    queryFn: () => ruleScope(bookKey!),
    enabled: !!bookKey && !chapter,
    retry: false,
  });
  const books = useQuery({
    queryKey: ['ruleBooks'],
    enabled: !bookKey && !chapter,
    retry: false,
    queryFn: async () =>
      Promise.all(
        (await api.listBooks({ replacementScopes: !globalThis.crypto?.subtle })).books.map(async (b) => ({
          title: b.title,
          id: await ruleScope(b.bookKey, b),
        })),
      ),
  });
  const [draft, setDraft] = useState<Draft>();
  const [note, setNote] = useState('');
  const [sample, setSample] = useState('');
  const [trialSample, setTrialSample] = useState('');
  const [trialBook, setTrialBook] = useState('');
  const [trialTranslation, setTrialTranslation] = useState(false);
  const [busy, setBusy] = useState(false);
  const [preview, setPreview] = useState<Outline>();
  const [, refresh] = useState(0);
  useEffect(() => onReaderStateChange((keys) => {
    if (ruleSelectionChanged(keys)) refresh((n) => n + 1);
  }), []);
  const [choice, setChoice] = useState(start === 'chapters' && targetId ? targetId : 'supplement');
  const allItems = query.data?.items ?? [];
  const items = (chapter ? allItems : orderedRules(allItems)).filter(
    (i) => !bookKey || !('book' in i.data) || i.data.book === null || i.data.book === scope.data,
  );
  const target = kind === start && targetId ? items.find((i) => i.id === targetId) : undefined;
  if (chapter && target) items.sort((a, b) => Number(b === target) - Number(a === target));
  // A proposal can focus a rule, but must not change its execution priority.
  const targetRow = useRef<HTMLDivElement>(null);
  useEffect(() => {
    if (!chapter && target && !draft) targetRow.current?.scrollIntoView?.({ block: 'nearest' });
  }, [chapter, target, draft]);
  const movable = items.filter((item) => !item.hasConflict && 'find' in item.data);
  const refreshReaders = (...changes: (Rule | null | undefined)[]) => {
    const global = changes.some((rule) => rule && 'book' in rule && rule.book === null);
    onRefresh?.(global ? null : bookKey ?? null);
  };
  const move = (item: Draft, step: number) => {
    const adjacent = movable[movable.indexOf(item) + step];
    if (!adjacent) return;
    try {
      swapRules(allItems, item.id, adjacent.id);
    } catch {
      setNote('未能保存替换顺序，请检查云库连接。');
      return;
    }
    setNote('');
    refresh((n) => n + 1);
    refreshReaders(item.data, adjacent.data);
  };
  const candidates = [
    ...presets,
    ...items.filter((i) => !i.hasConflict && 'pattern' in i.data).map((i) => i.data as ChapterRule),
  ];
  const rule = draft?.data;
  const edit = (patch: Partial<Rule>) => {
    if (draft) setDraft({ ...draft, data: { ...draft.data, ...patch } as Rule });
    setPreview(undefined);
    setNote('');
  };
  const run = async (fn: () => Promise<void>) => {
    setBusy(true);
    setNote('');
    try {
      await fn();
    } catch (err) {
      setNote((err as Error).message);
    } finally {
      setBusy(false);
    }
  };
  const create = () => {
    const id = newId();
    setNote('');
    setSample(selection ?? '');
    setPreview(undefined);
    setDraft({
      id,
      data: chapter
        ? { id, name: '', pattern: '', caseSensitive: false, multiLine: true, isBuiltin: false, samples: [] }
        : {
            find: selection ?? '',
            replacement: '',
            book: scope.data ?? null,
            regex: false,
            translation: false,
          },
    });
  };
  const commit = async (item: Draft, remove = false) => {
    const { id, revision, data } = item;
    const library = libraryStorageKey(kind);
    if (remove && !confirm('从云库删除这条规则？已经应用的分章目录仍会保留。')) return;
    if (remove) await api.deleteReadingData(kind, id, revision);
    else {
      if ('pattern' in data) {
        if (!data.name.trim() || !data.pattern.trim()) throw Error('请填写名称和分章表达式。');
        if (new RegExp(data.pattern, data.caseSensitive ? '' : 'i').test(''))
          throw Error('分章表达式不能匹配空行。');
      } else if (!data.find) throw Error('请填写查找内容。');
      await api.upsertReadingData(kind, id, data, revision);
    }
    if (library !== libraryStorageKey(kind)) return;
    if (!chapter && (remove || !revision)) {
      try {
        enableRule(id, !remove);
        const ids = orderedRules(allItems).map((i) => i.id).filter((key) => key !== id);
        if (!remove) ids.push(id);
        saveRuleOrder(ids);
        await cloudState.flush();
      } catch {
        setNote('规则已更新，启用状态或顺序未能保存到云库。');
      }
    }
    setDraft(undefined);
    setPreview(undefined);
    await client.invalidateQueries({ queryKey: ['readingData', kind] });
    // Narrowing a global rule must also remove it from the other book.
    if (!chapter) refreshReaders(data, allItems.find((i) => i.id === id)?.data);
    else if (!remove) setChoice(id);
  };
  const scan = async (proposal?: ChapterRule) => {
    const selected = proposal ?? candidates.find((r) => r.id === choice);
    if (!bridge || (!selected && choice !== 'supplement' && choice !== 'headings'))
      throw Error('请选择可用的分章规则。');
    if (selected && (!selected.pattern || new RegExp(selected.pattern).test('')))
      throw Error('分章表达式不能匹配空行。');
    setPreview(undefined);
    const rows: OutlineRow[] = JSON.parse(
      await bridge.call<string>(
        'scanEpubOutline',
        selected ?? (choice === 'supplement' ? { supplement: true } : null),
      ),
    );
    if (!rows.length) throw Error('没有匹配的标题，已保留原目录。');
    setPreview({ name: selected?.name || (choice === 'supplement' ? '补齐目录' : '正文标题'), rows });
  };
  const test = async (proposal?: Draft) => {
    const rule = proposal && 'find' in proposal.data ? proposal.data : undefined;
    if (rule && !rule.find) throw Error('请填写查找内容。');
    const list = allItems.filter((item): item is ReadingDataItem<DisplayRule> => 'find' in item.data);
    if (proposal && rule) {
      const index = list.findIndex((item) => item.id === proposal.id);
      if (index < 0) list.push({ id: proposal.id, data: rule });
      else list[index] = { ...list[index], data: rule };
    }
    const translation = rule?.translation ?? trialTranslation;
    const rules = activeDisplayRules(
      list,
      rule?.book ?? scope.data ?? (proposal ? undefined : trialBook),
      translation,
      proposal?.id,
    );
    if (!rules.length) throw Error('当前范围没有启用的替换规则。');
    const text = proposal ? sample : trialSample;
    const lines = text ? [text] : translation ? undefined : await bridge?.call<string[]>('cleanupSample');
    if (!lines?.length) throw Error('请填写一段试用文字。');
    let warning = '';
    const edits = await previewEdits(lines, rules, (message) => { warning = message; }, true);
    const results = edits.map(([i, value]) => lines[i] + ' → ' + (value || '移除')).join('\n');
    setNote(warning + (edits.length ? '匹配 ' + edits.length + ' 段。\n' + results : '没有产生替换。'));
  };
  return (
    <fieldset disabled={busy} className="min-w-0 space-y-3 text-sm">
      {!replacementsOnly && (
        <div className="flex items-center gap-2">
          {(['replacements', 'chapters'] as const).map((k, i) => (
            <button
              key={k}
              className={kind === k ? action : 'px-3 py-2'}
              disabled={!!draft}
              onClick={() => {
                setKind(k);
                setPreview(undefined);
                setNote('');
              }}
            >
              {i ? '分章设置' : '替换规则'}
            </button>
          ))}
        </div>
      )}
      {query.isError && <p role="alert">无法读取云端规则。
        <button type="button" className={action} onClick={() => void query.refetch()}>重试</button>
      </p>}
      {kind === start && targetId && !draft && query.isSuccess && (chapter || !scope.isLoading) && (
        <p role="status">{target && !target.hasConflict ? '已定位会话中的规则，请核对后再应用。' : '原规则已变化或不可用，请核对当前列表。'}</p>
      )}
      {chapter && bridge && !draft && (
        <>
          <p>当前目录 · {outline?.name ?? '原书目录'}</p>
          <select
            aria-label="目录来源"
            className={field}
            value={choice}
            onChange={(e) => {
              setChoice(e.target.value);
              setPreview(undefined);
              setNote('');
            }}
          >
            <option value="supplement">补齐原目录</option>
            <option value="headings">正文标题</option>
            {candidates.map((r) => (
              <option key={r.id} value={r.id}>
                {r.name}
              </option>
            ))}
          </select>
          <div className="flex gap-3">
            <button className={action} onClick={() => void run(() => scan())}>
              预览目录
            </button>
            {outline && (
              <button
                onClick={() =>
                  void run(async () => {
                    onOutline?.();
                    setPreview(undefined);
                  })
                }
              >
                恢复原目录
              </button>
            )}
          </div>
        </>
      )}
      {!chapter && (
        <p className="text-xs leading-relaxed opacity-75">
          按列表从上到下依次替换，仅修改显示，原书和译文缓存保持原样。规则、启用状态和顺序都随云库保存。
        </p>
      )}
      {!chapter && (bookKey ? scope.isError : books.isError) && (
        <p role="alert">未能读取单书范围。
          <button type="button" className={action}
            onClick={() => void (bookKey ? scope.refetch() : books.refetch())}>重试</button>
        </p>
      )}
      {!draft && query.isSuccess && (
        <button className={action} disabled={!!bookKey && !chapter && !scope.data} onClick={create}>
          {chapter ? '新建分章规则' : selection ? '替换选文' : '新增替换'}
        </button>
      )}
      {!chapter && !draft && movable.length > 0 && (
        <details className="space-y-2">
          <summary className="cursor-pointer py-1">试用已启用的规则</summary>
          {!bookKey && !!books.data?.length && (
            <select className={field} aria-label="试用范围" value={trialBook}
              onChange={(e) => { setTrialBook(e.target.value); setNote(''); }}>
              <option value="">仅全库规则</option>
              {books.data.map((book) => (
                <option key={book.id} value={book.id}>{book.title} · {book.id.slice(0, 6)}</option>
              ))}
            </select>
          )}
          <select className={field} aria-label="试用内容" value={trialTranslation ? 'translation' : 'source'}
            onChange={(e) => { setTrialTranslation(e.target.value === 'translation'); setNote(''); }}>
            <option value="source">原文</option>
            <option value="translation">译文</option>
          </select>
          <textarea className={field} aria-label="顺序试用文字"
            placeholder={bridge && !trialTranslation ? '留空用本章样例' : '请填写试用文字'}
            value={trialSample} onChange={(e) => { setTrialSample(e.target.value); setNote(''); }} />
          <button type="button" className={action} disabled={!!bookKey && scope.isLoading}
            onClick={() => void run(() => test())}>预览当前顺序</button>
        </details>
      )}
      {rule && draft && (
        <div className="space-y-3">
          {'pattern' in rule ? (
            <>
              <input
                className={field}
                placeholder="规则名称"
                value={rule.name}
                onChange={(e) => edit({ name: e.target.value })}
              />
              <input
                className={field}
                placeholder="分章表达式"
                value={rule.pattern}
                onChange={(e) => edit({ pattern: e.target.value })}
              />
              <div className="flex gap-4">
                <label>
                  <input
                    type="checkbox"
                    checked={rule.caseSensitive}
                    onChange={(e) => edit({ caseSensitive: e.target.checked })}
                  />{' '}
                  区分大小写
                </label>
                <label>
                  <input
                    type="checkbox"
                    checked={rule.multiLine}
                    onChange={(e) => edit({ multiLine: e.target.checked })}
                  />{' '}
                  多行
                </label>
              </div>
              <textarea
                className={field}
                placeholder="每行一条标题样例"
                value={rule.samples.join('\n')}
                onChange={(e) => edit({ samples: e.target.value.split('\n') })}
              />
              <button
                className={action}
                onClick={() =>
                  void run(async () => {
                    const re = new RegExp(
                      rule.pattern,
                      (rule.caseSensitive ? '' : 'i') + (rule.multiLine ? 'm' : ''),
                    );
                    const url = (import.meta.env.ANX_ENGINE_URL || '/foliate-js/src/') + 'heading-worker.js';
                    const matcher = headingMatcher(url, re);
                    try {
                      const found = await matcher.match(rule.samples);
                      setNote(rule.samples.map((t, i) => (found[i] ? '✓ ' : '× ') + t).join('\n') ||
                        '请填写标题样例。');
                    } finally {
                      matcher.close();
                    }
                  })
                }
              >
                测试样例
              </button>
              {bridge && (
                <button className="ml-3" onClick={() => void run(() => scan(rule))}>
                  预览本书目录
                </button>
              )}
            </>
          ) : (
            <>
              <select
                aria-label="替换范围"
                className={field}
                value={rule.book ?? ''}
                onChange={(e) => edit({ book: e.target.value || null })}
              >
                <option value="">全库</option>
                {scope.data && <option value={scope.data}>仅本书</option>}
                {books.data?.map((b) => (
                  <option key={b.id} value={b.id}>
                    {b.title} · {b.id.slice(0, 6)}
                  </option>
                ))}
                {rule.book && rule.book !== scope.data && !books.data?.some((b) => b.id === rule.book) && (
                  <option value={rule.book}>原书 · {rule.book.slice(0, 6)}</option>
                )}
              </select>
              <input
                className={field}
                placeholder="查找内容"
                value={rule.find}
                onChange={(e) => edit({ find: e.target.value })}
              />
              <input
                className={field}
                placeholder="替换为，留空即移除"
                value={rule.replacement}
                onChange={(e) => edit({ replacement: e.target.value })}
              />
              <div className="flex flex-wrap gap-4">
                <label>
                  <input
                    type="checkbox"
                    checked={rule.regex}
                    onChange={(e) => edit({ regex: e.target.checked })}
                  />{' '}
                  正则表达式
                </label>
                <label>
                  <input
                    type="checkbox"
                    checked={rule.translation}
                    onChange={(e) => edit({ translation: e.target.checked })}
                  />{' '}
                  仅替换译文
                </label>
              </div>
              <textarea
                className={field}
                placeholder={bridge && !rule.translation ? '试用文字，留空用本章样例' : '试用文字'}
                value={sample}
                onChange={(e) => { setSample(e.target.value); setNote(''); }}
              />
              <p className="text-xs opacity-75">预览时将这条规则视为已启用，与其他已启用的规则按顺序执行。</p>
              <button className={action} onClick={() => void run(() => test(draft))}>
                预览替换
              </button>
            </>
          )}
          <div className="flex gap-4">
            <button className={action} onClick={() => void run(() => commit(draft))}>
              保存规则
            </button>
            <button
              onClick={() => {
                setDraft(undefined);
                setNote('');
                setPreview(undefined);
              }}
            >
              取消
            </button>
          </div>
        </div>
      )}
      {preview && (
        <div className="space-y-2">
          <p>匹配 {preview.rows.length} 项 · 应用后随云库保存到这一版书</p>
          <p className="text-xs opacity-75">点标题预览章头，可继续查看整章，不改变阅读位置。</p>
          {bridge && <OutlinePreview rows={preview.rows} bridge={bridge} />}
          <button
            className={action}
            onClick={() =>
              void run(async () => {
                onOutline?.(preview);
                setPreview(undefined);
              })
            }
          >
            应用到本书
          </button>
        </div>
      )}
      {note && (
        <p role="status" className="max-h-64 overflow-auto whitespace-pre-wrap break-all">
          {note}
        </p>
      )}
      {!draft &&
        items.map((item) => (
          <div
            key={item.id}
            ref={item === target ? targetRow : undefined}
            aria-current={item === target ? 'true' : undefined}
            className="aria-[current=true]:bg-[var(--anx-primary-container)] flex flex-wrap items-center gap-2 border-t border-[var(--anx-outline-variant)] py-2"
          >
            {'find' in item.data && (
              <input
                type="checkbox"
                aria-label={'启用 ' + item.data.find}
                disabled={item.hasConflict}
                checked={ruleEnabled(item.id)}
                onChange={(e) => {
                  try {
                    enableRule(item.id, e.target.checked);
                  } catch {
                    setNote('未能保存规则的启用状态，请检查云库连接。');
                    return;
                  }
                  setNote('');
                  refresh((n) => n + 1);
                  refreshReaders(item.data);
                }}
              />
            )}
            <span className="min-w-0 flex-1 break-all">
              {'pattern' in item.data ? (
                item.data.name
              ) : (
                <>
                  {item.data.find} → {item.data.replacement || '移除'}
                  <small className="block opacity-70">
                    {item.data.translation ? '译文' : '原文'} ·{' '}
                    {item.data.book === null
                      ? '全库'
                      : bookKey
                        ? '本书'
                        : (books.data?.find((b) => b.id === (item.data as DisplayRule).book)?.title ??
                          '单书')}
                  </small>
                </>
              )}
            </span>
            {item.hasConflict ? (
              <details className="w-full rounded-xl border p-3">
                <summary className="cursor-pointer">核对规则版本</summary>
                {item.conflictVersions?.map(({ stamp, data }, index) => (
                  <div key={stamp} className="mt-3 space-y-2 border-t pt-2">
                    <p>版本 {index + 1}</p>
                    <pre className="whitespace-pre-wrap break-words font-sans">
                      {data == null ? '删除规则' : JSON.stringify(data, null, 2)}
                    </pre>
                    <button className={action} type="button" disabled={busy || !item.revision}
                      onClick={() => void run(async () => {
                        try {
                          await api.resolveReadingItem(kind, item.id, item.revision!, stamp);
                        } catch {
                          throw Error('未能保存，规则可能已经变化。请核对最新版本再选择。');
                        } finally {
                          await client.invalidateQueries({ queryKey: ['readingData', kind] });
                        }
                        if (!chapter) refreshReaders(item.data, data);
                      })}>
                      使用版本 {index + 1}
                    </button>
                  </div>
                ))}
                {!item.conflictVersions?.length && <p>当前版本暂时无法核对，请检查云库连接。</p>}
              </details>
            ) : (
              <>
                {'find' in item.data && movable.length > 1 && (
                  <div className="flex">
                    <button type="button" aria-label={'上移 ' + item.data.find} title="上移"
                      className="grid size-10 place-items-center rounded-lg disabled:opacity-30"
                      disabled={item === movable[0]} onClick={() => move(item, -1)}>
                      <ArrowUp size={18} />
                    </button>
                    <button type="button" aria-label={'下移 ' + item.data.find} title="下移"
                      className="grid size-10 place-items-center rounded-lg disabled:opacity-30"
                      disabled={item === movable.at(-1)} onClick={() => move(item, 1)}>
                      <ArrowDown size={18} />
                    </button>
                  </div>
                )}
                {item === target && 'find' in item.data && bridge && (
                  <button className="p-1" onClick={() => void run(() => test(item))}>预览替换</button>
                )}
                <button
                  className="p-1"
                  onClick={() => {
                    setDraft(item);
                    setNote('');
                    setPreview(undefined);
                    setSample('');
                  }}
                >
                  编辑
                </button>
                <button className="p-1" onClick={() => void run(() => commit(item, true))}>
                  删除
                </button>
              </>
            )}
          </div>
        ))}
    </fieldset>
  );
}

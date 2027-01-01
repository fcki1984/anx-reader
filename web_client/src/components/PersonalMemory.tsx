import { useEffect, useMemo, useState, type ReactNode } from 'react';
import { Link } from 'react-router-dom';
import { useNativeHost } from '../nativeHost';
import { cloudState } from '../api/cloudState';
import { MemoryPreview } from './MemoryPreview';
import { useAiSettings } from './useAiSettings';
import { useQuery, useQueryClient } from '@tanstack/react-query';
import { api, ApiError } from '../api/client';
import { CompanionVersions } from './CompanionVersions';
import { hasTaskDefault, optionalChoices, taskDefault } from '../api/optionalModels';
import { ReferenceDialog } from '../reader/ReferenceDialog';
import {
  canUndoChange,
  clearPending,
  pendingMerges,
  forgetWrite,
  memorySnapshot,
  type MemorySnapshot,
  saveMemory,
  hasLegacyMemoryRefusal,
  lastUsed,
  localMemory,
  memoryEvent,
  memoryReport,
  memorySettings,
  restoreMemory,
  saveLocalMemory,
  saveMemorySettings,
  settingsKey,
  memoryPairReview,
  type LocalMemory,
  type MemoryPair,
  type MemorySource,
  stopPendingMemory,
  writeMemories,
  type MemoryItem,
} from '../api/personalMemory';

const button =
  'min-h-10 rounded-xl border border-[var(--anx-outline-variant)] px-3 py-1 text-sm disabled:opacity-45';
const field =
  'w-full min-w-0 rounded-lg border border-[var(--anx-outline-variant)] bg-[var(--anx-surface)] p-2 text-sm';
const row = 'flex flex-wrap items-center gap-2';
const concurrentEdit = '其他设备已修改记忆。请核对云端最新内容后再保存。';
const defaults = '记住我明确表达的长期事实、阅读偏好、回答风格和语言偏好、学习目标，以及我对旧信息的明确更正。';
export function useMemoryChanges() {
  const [, refresh] = useState(0);
  useEffect(() => {
    const update = () => refresh((n) => n + 1);
    window.addEventListener(memoryEvent, update);
    window.addEventListener('anx:cloud-state', update);
    return () => {
      window.removeEventListener(memoryEvent, update);
      window.removeEventListener('anx:cloud-state', update);
    };
  }, []);
}

function SourceLink({ sessionId, messageId, children, onOpen }: {
  sessionId: string; messageId?: string; children: ReactNode; onOpen?: () => void;
}) {
  const embedded = useNativeHost();
  const href = '/ai?session=' + encodeURIComponent(sessionId) +
    (messageId ? '&message=' + encodeURIComponent(messageId) : '');
  const style = 'inline-block py-1 text-[var(--anx-primary)] underline';
  return embedded
    ? <Link className={style} to={href} onClick={onOpen}>{children}</Link>
    : <a className={style} href={href}>{children}</a>;
}

function Sources({ sources = [], session, onOpen }: {
  sources?: MemorySource[]; session?: string; onOpen?: () => void;
}) {
  const links = sources.map((source, i) => (
    <SourceLink key={JSON.stringify([source.sessionId, source.messageId])} {...source} onOpen={onOpen}>
      {sources.length > 1 ? '来源提问 ' + (i + 1) : '来源提问'}
    </SourceLink>
  ));
  if (session && !sources.some(source => source.sessionId === session)) {
    links.push(<SourceLink key="session" sessionId={session} onOpen={onOpen}>来源会话</SourceLink>);
  }
  if (!links.length) return null;
  if (links.length === 1) return <div>{links}</div>;
  return (
    <details>
      <summary className="cursor-pointer py-1">查看来源（{links.length}）</summary>
      <div className={row + ' max-h-[34dvh] overflow-y-auto'}>{links}</div>
    </details>
  );
}

export function AutomaticMemory({ expanded = false, modelLink }: {
  expanded?: boolean; modelLink?: ReactNode;
} = {}) {
  useMemoryChanges();
  const { values, set, saved, merge } = useAiSettings(settingsKey(), memorySettings);
  const [status, show] = useState('');
  const [saving, setSaving] = useState(false);
  const services = useQuery({ queryKey: ['servicesConfig'], queryFn: () => api.getServicesConfig() });
  const models = optionalChoices(services.data, 'memory');
  const shared = hasTaskDefault(services.data, 'memory') || values.route === 'default' || !values.route;
  const current = shared ? taskDefault(services.data, 'memory') : models.find((m) => m.route === values.route);
  const report = memoryReport();
  const active = memorySettings();
  return (
    <section className="anx-panel min-w-0 p-4 [overflow-wrap:anywhere]">
      <details open={expanded || undefined}>
        <summary className="cursor-pointer font-semibold">记忆 · 当前云库</summary>
        <p className="mt-2 text-sm">
          开启后，书内外对话和想法、批注 @AI 每轮都会把本云库全部生效记忆发给对话供应商。无关条目也会发送并占用上下文。关闭后停止发送和自动提取，保留已有记忆。
        </p>
        <form
          className="mt-3 grid gap-3 text-sm"
          onChange={() => show('')}
          onSubmit={async (e) => {
            e.preventDefault();
            if (saving) return;
            setSaving(true);
            const scope = settingsKey();
            try {
              const before = memorySettings();
              const next = merge({
                ...values,
                ...(shared && { route: 'default', effort: 'auto' }),
                rules: values.rules.trim(),
              });
              if (next.enabled !== before.enabled || next.attachAll !== before.attachAll) next.scope = 'global';
              const changed = Object.keys(next).some(key =>
                next[key as keyof typeof next] !== before[key as keyof typeof before]);
              if (changed) saveMemorySettings(next);
              await cloudState.flush();
              if (scope !== settingsKey()) return;
              saved();
              if (changed) {
                try { await stopPendingMemory(); }
                catch {
                  show('设置已保存，但未能确认旧的提取是否已停止。请检查最近的记忆。');
                  return;
                }
              }
              show('已保存记忆设置');
            } catch {
              show('云端未确认保存，请核对未保存的记忆设置。');
            } finally {
              setSaving(false);
            }
          }}
        >
          <fieldset disabled={saving} className="grid min-w-0 gap-3">
            <div className={row}>
              {values.enabled && !values.attachAll && (
                <p>旧版只自动保存，尚未授权发送已有记忆。
                  <button type="button" className="underline" onClick={() => set({ ...values, enabled: false })}>
                    停止旧版自动保存
                  </button>
                </p>
              )}
              <label>
                <input
                  type="checkbox"
                  checked={values.enabled && values.attachAll}
                  onChange={(e) => set({ ...values, enabled: e.target.checked, attachAll: e.target.checked })}
                />{' '}
                开启记忆
              </label>
            </div>
            {active.enabled && active.attachAll && active.scope !== 'global' && hasLegacyMemoryRefusal() && (
              <small>旧版中单独关闭记忆的会话仍停用记忆。下次更改并保存此开关后，所有会话统一生效。</small>
            )}
            <div className={row}>
              <span className="font-medium">提取模型 · {current?.label ?? '未配置或不可用'}</span>
              {modelLink}
            </div>
            {!current && <p>没有可用的提取模型时，仍能手动管理记忆，主对话照常进行。</p>}
            <p>
              回答保存后，后台只从你这次写下的内容提取长期信息。即使附了图片或选文，你另写的偏好仍可记住。
              选文、图片、引用、代码和 AI 回复不作为记忆来源。重答和 @AI 不提取。
            </p>
            <details>
              <summary className="cursor-pointer py-1">哪些内容会发给模型？</summary>
              <p>提取模型会收到你本轮的独立表达和提取规则。单独写「不要记住」等明确指令会停止本轮提取。要确保内容不发给提取模型，请先关闭记忆。</p>
              <p>
                只有已收到本轮记忆的对话模型才能对照这些记忆查重、更正。两项任务使用同一模型和接口时可一起核对。
                不同时，提取模型看不到整库记忆，发现新信息后可能再调用本轮对话模型核对。后台请求可能另行收费。
              </p>
              <p>明确更正可更新原来的自动记忆，并保留更正前的内容。暂停、手动修改或存在冲突的记忆受到保护。</p>
            </details>
            <label>
              自动记忆规则
              <textarea
                className={field}
                rows={4}
                value={values.rules}
                placeholder={defaults}
                onChange={(e) => set({ ...values, rules: e.target.value })}
              />
            </label>
            <small>
              留空采用默认规则。不得保存引文、敏感信息或拒绝记录的内容。
            </small>
            <div className={row}>
              <button
                type="button"
                className={button}
                onClick={() => {
                  set({ ...values, rules: '' });
                  show('保存后恢复默认规则');
                }}
              >
                恢复默认规则
              </button>
              <button type="submit" className={button}>
                保存记忆设置
              </button>
            </div>
          </fieldset>
          {status && <span role="status">{status}</span>}
        </form>
        {!saving && active.enabled && active.attachAll && <MemoryPreview />}
        {report.time && (
          <div className="mt-3 space-y-1 text-sm" role="status">
            <p>上次检查 · {new Date(report.time).toLocaleString()} · {report.status}</p>
            {report.sessionId && report.messageId && (
              <SourceLink sessionId={report.sessionId} messageId={report.messageId}>查看这次提问</SourceLink>
            )}
          </div>
        )}
        <p className="text-sm">
          当前云库记录的调用 {report.calls}（含核对） · 输入 {report.inputTokens ?? '未知'} · 输出{' '}
          {report.outputTokens ?? '未知'} · 缓存命中 {report.cacheReadTokens ?? '未知'}
        </p>
      </details>
    </section>
  );
}

type Editing = {
  originals: MemorySnapshot[]; text: string; tags: string; source: string; paused: boolean;
};

function editing(items: MemoryItem[]): Editing {
  const originals = items.map(memorySnapshot);
  const first = originals.length === 1 ? originals[0].local : undefined;
  return {
    originals,
    text: items.map(m => m.data.text).join('\n'),
    tags: [...new Set(items.flatMap(m => m.data.tags))].join(', '),
    source: first?.source ?? (items.length > 1 ? '手动合并' : items.length ? '' : '手动添加'),
    paused: originals.some(m => m.local.paused),
  };
}

// A second browser may have changed a tag or paused an entry while this
// person was changing its wording. Keep only the fields edited here.
function continueEditing(edit: Editing, current: MemoryItem[]) {
  const latest = editing(current);
  const before = edit.originals;
  const oldTags = [...new Set(before.flatMap(({ item }) => item.data.tags))].join(', ');
  const oldSource = before.length === 1 ? (before[0].local.source ?? '') : '手动合并';
  if (edit.text !== before.map(({ item }) => item.data.text).join('\n')) latest.text = edit.text;
  if (edit.tags !== oldTags) latest.tags = edit.tags;
  if (edit.source !== oldSource) latest.source = edit.source;
  if (edit.paused !== before.some(o => o.local.paused)) latest.paused = edit.paused;
  return latest;
}

function Suggestions({ items, review }: { items: MemoryItem[]; review: (items: MemoryItem[]) => void }) {
  // Page only the suggestion display. The iterator covers the full inventory.
  const [shown, show] = useState(12);
  const pairs = useMemo(() => {
    const found: MemoryPair[] = [];
    for (const pair of memoryPairReview(items)) {
      found.push(pair);
      if (found.length > shown) break;
    }
    return found;
  }, [items, shown]);
  if (!pairs.length) return null;
  return (
    <details className="space-y-2">
      <summary className="cursor-pointer py-1 font-medium">核对相近记忆</summary>
      <p>文字相近也可能意思相反。请核对适用条件和否定词，只有确认后才会合并。</p>
      <div className="max-h-[42dvh] space-y-2 overflow-y-auto">
        {pairs.slice(0, shown).map(({ automatic, existing }) => (
          <aside className="space-y-2 rounded-xl border p-3" key={automatic.id + ' ' + existing.id}>
            <p className="font-medium">自动候选与现有记忆可能表达相近偏好</p>
            <p className="whitespace-pre-wrap">{automatic.data.text}</p>
            <p className="whitespace-pre-wrap border-t pt-2">{existing.data.text}</p>
            <button type="button" className={button} onClick={() => review([automatic, existing])}>
              选择两条以核对
            </button>
          </aside>
        ))}
        {pairs.length > shown && (
          <button type="button" className={button} onClick={() => show(shown + 12)}>显示更多相近记忆</button>
        )}
      </div>
    </details>
  );
}

function History({ item, local, restore, onOpen }: {
  item: MemoryItem; local: LocalMemory; restore: () => void; onOpen?: () => void;
}) {
  if (!local.originals?.length) return null;
  const action = local.corrected ? '自动更正' : local.edited ? '手动编辑' : '合并';
  const single = local.corrected || local.edited;
  const valid = single ? canUndoChange(item, local) : !!item.revision &&
    local.originals.every(o => o.revision && (o.id !== item.id || o.revision === item.revision));
  return (
    <details className="space-y-2" key={item.revision}>
      <summary className="cursor-pointer py-1">查看{action}前的原文</summary>
      <div className="max-h-[35dvh] space-y-2 overflow-y-auto">
        {local.originals.map(original => (
          <div className="border-t py-2" key={original.id}>
            <p className="whitespace-pre-wrap">{original.data.text}</p>
            <small>{[original.local.source, ...original.data.tags].filter(Boolean).join(' · ')}</small>
            <Sources sources={original.data.sources} session={original.local.session} onOpen={onOpen} />
          </div>
        ))}
      </div>
      {valid ? (
        <button type="button" className={button} onClick={() => {
          if (window.confirm('撤回' + action + '并恢复上面的原文？当前内容将被替换。')) restore();
        }}>撤回{action}</button>
      ) : <p>当前版本已变化或缺少版本信息。请核对原文，避免覆盖后来的修改。</p>}
    </details>
  );
}

const createId = () => String(Date.now() * 1000 + (crypto.getRandomValues(new Uint16Array(1))[0] % 1000));

export function UsedMemories({
  sessionId,
  messageId,
  book = false,
}: {
  sessionId: string;
  messageId: string;
  book?: boolean;
}) {
  useMemoryChanges();
  const [open, setOpen] = useState('');
  const ids = lastUsed(sessionId, messageId);
  if (!ids.length) return null;
  const key = JSON.stringify([settingsKey(), sessionId, messageId, ids]);
  return (
    <>
      <button
        type="button"
        className="my-1 min-h-9 rounded-xl border px-3 text-xs"
        onClick={() => setOpen(key)}
      >
        本轮已附带 {ids.length} 条个人记忆
      </button>
      {open === key && (
        <ReferenceDialog title="本轮已附带的个人记忆" guardReaderTouch={book} onClose={() => setOpen('')}>
          <div className="min-h-0 overflow-y-auto overscroll-contain px-1 py-2">
            <PersonalMemory
              key={key}
              sessionId={sessionId}
              messageId={messageId}
              onOpenSource={() => setOpen('')}
            />
          </div>
        </ReferenceDialog>
      )}
    </>
  );
}

export function PersonalMemory({
  sessionId, messageId, onOpenSource,
}: {
  sessionId?: string;
  messageId?: string;
  onOpenSource?: () => void;
}) {
  useMemoryChanges();
  const client = useQueryClient();
  const query = useQuery({
    queryKey: ['readingData', 'memories'],
    queryFn: () => api.listReadingData<MemoryItem['data']>('memories'),
  });
  const [edit, setEdit] = useState<Editing>();
  const [term, search] = useState('');
  const [filter, choose] = useState('all');
  const [usedOnly, limit] = useState(false);
  const focused = messageId !== undefined;
  const used = new Set(sessionId ? lastUsed(sessionId, messageId) : []);
  const [selected, select] = useState<MemoryItem[]>([]);
  const [busy, working] = useState(false);
  const [error, warn] = useState('');
  const report = memoryReport();
  const protectedIds = new Set(Array.isArray(report.protectedIds) ? report.protectedIds : []);
  const inventory = query.data?.items ?? [];
  const selectedIds = new Set(selected.map(m => m.id));
  const byId = new Map(inventory.map(item => [item.id, item]));
  const pending = inventory.filter(m => !focused || used.has(m.id)).filter(m => m.hasConflict);
  const matches = term.trim().toLowerCase();
  const list = inventory
    .filter(m => {
      if ((focused || usedOnly) && !used.has(m.id)) return false;
      const local = localMemory(m.id);
      if (filter === 'enabled' && (local.paused || m.hasConflict)) return false;
      if (filter === 'paused' && !local.paused) return false;
      if (filter === 'conflicts' && !m.hasConflict) return false;
      if (filter === 'protected' && !protectedIds.has(m.id)) return false;
      return !matches || [
        m.data.text, ...m.data.tags, local.source ?? '', local.session ?? '', local.automatic ? '自动记忆' : '',
        ...(m.data.sources ?? []).flatMap(source => [source.sessionId, source.messageId]),
        ...(m.conflictVersions ?? []).flatMap(({ data }) => data ? [data.text, ...data.tags] : []),
      ].some(value => value.toLowerCase().includes(matches));
    })
    .sort((a, b) => Number(b.id) - Number(a.id));
  const stale = edit?.originals.filter(({ item, local }) => {
    const current = byId.get(item.id);
    return current?.revision !== item.revision || current?.hasConflict ||
      JSON.stringify(localMemory(item.id)) !== JSON.stringify(local);
  }) ?? [];
  const latest = edit?.originals.map(({ item }) => byId.get(item.id))
    .filter((m): m is MemoryItem => !!m?.revision && !m.hasConflict) ?? [];
  const run = async (action: () => Promise<void>) => {
    if (busy) return;
    warn('');
    working(true);
    try {
      await action();
      await cloudState.flush();
      select([]);
      setEdit(undefined);
    } catch (e) {
      warn(e instanceof ApiError && e.status === 409
        ? concurrentEdit
        : e instanceof Error ? e.message : '保存失败，请刷新后核对。');
    } finally {
      working(false);
      void client.invalidateQueries({ queryKey: ['readingData', 'memories'] });
    }
  };
  function start(items: MemoryItem[]) {
    setEdit(editing(items));
    warn('');
  }
  async function save(form: Editing) {
    if (stale.length) throw new Error('记忆已变化，请先核对云端最新内容。');
    const id = form.originals.length === 1 ? form.originals[0].item.id : createId();
    const tags = [...new Set(form.tags.split(/[,，]/).map(s => s.trim()).filter(Boolean))];
    await saveMemory(id, form.originals, form.text.trim(), tags, form.source.trim(), form.paused);
  }
  const pause = (items: MemoryItem[], paused: boolean) =>
    void run(async () => {
      for (const m of items) saveLocalMemory(m.id, { ...localMemory(m.id), paused });
    });
  const forget = (items: MemoryItem[]) => {
    if (
      !window.confirm(
        '从当前云库忘记下列记忆？同步这些记忆的设备也会移除它们。更正、编辑和合并前的记录一并删除，已有的对话和笔记保留。\n\n' +
          items.map((m) => m.data.text).join('\n\n'),
      )
    )
      return;
    void run(async () => {
      await writeMemories(items.map(memorySnapshot).map(forgetWrite));
    });
  };
  return (
    <fieldset disabled={busy} className="min-w-0 space-y-3 text-sm [overflow-wrap:anywhere]">
      <p>
        {focused
          ? '这里显示本轮选用的记忆在当前云库中的最新内容。修改不会改变已发出的内容，下次发问以云库的记忆设置为准。'
          : '正文、标签、来源、暂停状态和变更前的原文保存在当前云库。开启记忆时，每轮对话都会附带全部生效的记忆。暂停和冲突中的记忆不发送。'}
      </p>
      {!focused &&
        !busy &&
        pendingMerges().map(({ key, originals }) => (
          <details key={key}>
            <summary className="cursor-pointer">
              合并结果待核对，查看云库保留的 {originals.length} 条原记录
            </summary>
            <p>请刷新后检查云库。需要时可复制下方原文重新添加。移除待核对记录不会更改已保存的记忆。</p>
            {originals.map((o) => (
              <div key={o.id} className="whitespace-pre-wrap border-t py-2">
                {o.data.text}
                <div>{[o.local.source, ...o.data.tags].filter(Boolean).join(' · ')}</div>
              </div>
            ))}
            <button
              type="button"
              className={button}
              onClick={() => {
                if (window.confirm('已经核对合并结果并保留了需要的原文？')) clearPending(key);
              }}
            >
              移除待核对记录
            </button>
          </details>
        ))}
      {!focused && !edit && !selected.length && !busy && (
        <Suggestions items={inventory} review={items => {
          search('');
          choose('all');
          limit(false);
          select(items);
        }} />
      )}
      <input
        className={field}
        type="search"
        aria-label="搜索记忆"
        placeholder="搜索正文、标签或来源"
        value={term}
        onChange={(e) => {
          search(e.target.value);
          select([]);
        }}
      />
      <div className={row}>
        {!focused && sessionId && (used.size > 0 || usedOnly) && (
          <label>
            <input
              type="checkbox"
              checked={usedOnly}
              onChange={(e) => {
                limit(e.target.checked);
                select([]);
              }}
            />{' '}
            仅看本对话最近一轮附带的记忆
          </label>
        )}
        {[
          ['all', '全部'], ['enabled', '已启用'], ['paused', '已暂停'],
          ...(pending.length || filter === 'conflicts' ? [['conflicts', '待核对版本（' + pending.length + '）']] : []),
          ...(!focused && (protectedIds.size || filter === 'protected') ? [['protected', '上次保留的记忆']] : []),
        ].map(([flag, label]) => {
          return (
            <button
              type="button"
              className={button}
              key={flag}
              aria-pressed={filter === flag}
              onClick={() => {
                choose(flag);
                select([]);
              }}
            >
              {label}
            </button>
          );
        })}
      </div>
      {!edit && (
        <div className={row}>
          {!selected.length ? (
            !focused && (
              <button type="button" className={button} onClick={() => start([])}>
                新增记忆
              </button>
            )
          ) : (
            <>
              <span>已选 {selected.length} 条</span>
              <button
                type="button"
                className={button}
                onClick={() => select(list.filter((m) => !m.hasConflict && !!m.revision))}
              >
                全选当前结果
              </button>
              <button
                type="button"
                className={button}
                disabled={selected.length < 2}
                onClick={() => start(selected)}
              >
                合并记忆
              </button>
              <button type="button" className={button} onClick={() => pause(selected, true)}>
                暂停所选
              </button>
              <button type="button" className={button} onClick={() => pause(selected, false)}>
                启用所选
              </button>
              <button type="button" className={button} onClick={() => forget(selected)}>
                忘记所选
              </button>
              <button type="button" className={button} onClick={() => select([])}>
                取消选择
              </button>
            </>
          )}
        </div>
      )}
      {edit && (
        <form
          className="space-y-2"
          onSubmit={(e) => {
            e.preventDefault();
            void run(() => save(edit));
          }}
        >
          {!!stale.length && (
            <div className="space-y-2 rounded-xl border p-3" role="alert">
              <p>云端内容或状态已变化。你的输入已保留，请核对后继续。</p>
              {stale.map(({ item }) => {
                const current = byId.get(item.id);
                if (!current) return <p key={item.id}>原记忆已删除</p>;
                const info = localMemory(item.id);
                return <div key={item.id}>
                  <p className="whitespace-pre-wrap">{current.data.text}</p>
                  <small>{[current.hasConflict ? '待核对' : info.paused ? '已暂停' : '已启用',
                    info.source, ...current.data.tags].filter(Boolean).join(' · ')}</small>
                </div>;
              })}
              {latest.length === edit.originals.length && (
                <button type="button" className={button} onClick={() => {
                  setEdit(continueEditing(edit, latest));
                  warn('');
                }}>保留输入，按最新版本继续编辑</button>
              )}
            </div>
          )}
          <label>
            记忆内容（{edit.text.length} 字符）
            <textarea
              className={field}
              rows={4}
              required
              value={edit.text}
              onChange={(e) => setEdit({ ...edit, text: e.target.value })}
            />
          </label>
          <label>
            记忆标签
            <input
              className={field}
              value={edit.tags}
              onChange={(e) => setEdit({ ...edit, tags: e.target.value })}
            />
          </label>
          <label>
            来源
            <input
              className={field}
              value={edit.source}
              onChange={(e) => setEdit({ ...edit, source: e.target.value })}
            />
          </label>
          <label className="block">
            <input
              type="checkbox"
              checked={!edit.paused}
              onChange={(e) => setEdit({ ...edit, paused: !e.target.checked })}
            />
            允许在当前云库选用
          </label>
          <div className={row}>
            <button className={button} disabled={!edit.text.trim() || !!stale.length}>
              {edit.originals.length > 1 ? '确认合并' : '保存记忆'}
            </button>
            <button className={button} type="button" onClick={() => setEdit(undefined)}>
              取消编辑
            </button>
          </div>
        </form>
      )}
      {error && !(stale.length && error === concurrentEdit) && <p role="alert">{error}</p>}
      {query.isError && (
        <button type="button" onClick={() => void query.refetch()}>
          加载失败，重新读取记忆
        </button>
      )}
      {query.isPending && <p role="status">正在读取记忆…</p>}
      {query.isSuccess && !list.length && (
        <p>
          {focused && !term && filter === 'all' ? '本轮附带的记忆已删除或暂时不可用。' : '没有匹配的记忆'}
        </p>
      )}
      {list.map((m) => {
        const local = localMemory(m.id);
        const sourceLinks = m.data.sources ?? [];
        const date = new Date(Number(m.id) / 1000);
        return (
          <article className="min-w-0 space-y-1 rounded-xl border p-3" key={m.id}>
            <label className="flex items-start gap-2 whitespace-pre-wrap">
              <input
                type="checkbox"
                className="mt-1 shrink-0"
                disabled={!!edit || m.hasConflict || !m.revision}
                checked={selectedIds.has(m.id)}
                onChange={(e) =>
                  select(e.target.checked ? [...selected, m] : selected.filter((s) => s.id !== m.id))
                }
              />
              <span className="min-w-0">{m.data.text}</span>
            </label>
            <small>
              {[
                m.hasConflict ? '待核对' : local.paused ? '已暂停' : '已启用',
                local.edited ? '已手动编辑' : local.corrected ? '已自动更正' :
                  local.automatic || (!local.manual && sourceLinks.length) ? '自动记忆' : '',
                local.source === '自动记忆' ? '' : local.source,
                date.toLocaleDateString(),
                ...m.data.tags,
              ]
                .filter(Boolean)
                .join(' · ')}
            </small>
            <Sources sources={sourceLinks} session={local.session} onOpen={onOpenSource} />
            {!focused && protectedIds.has(m.id) && <p>上次自动检查保留了这条记忆，请核对是否需要更正。</p>}
            {!focused && !m.hasConflict && !edit && !selected.length &&
              <History item={m} local={local} onOpen={onOpenSource} restore={() => void run(() => restoreMemory(m))} />}
            {m.hasConflict ? (
              <CompanionVersions kind="memories" item={m} disabled={busy || !!edit || selected.length > 0} />
            ) : (
              !edit &&
              selected.length === 0 && (
                <div className={row}>
                  <button type="button" className={button} onClick={() => start([m])}>
                    编辑
                  </button>
                  <button type="button" className={button} onClick={() => pause([m], !local.paused)}>
                    {local.paused ? '启用' : '暂停'}
                  </button>
                  <button type="button" className={button} onClick={() => forget([m])}>
                    忘记
                  </button>
                </div>
              )
            )}
          </article>
        );
      })}
    </fieldset>
  );
}

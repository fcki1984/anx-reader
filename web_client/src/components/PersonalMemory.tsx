import { useEffect, useMemo, useState } from 'react';
import { Link } from 'react-router-dom';
import { useNativeHost } from '../nativeHost';
import { cloudState } from '../api/cloudState';
import { MemoryPreview } from './MemoryPreview';
import { useAiSettings } from './useAiSettings';
import { useQuery, useQueryClient } from '@tanstack/react-query';
import { api } from '../api/client';
import { CompanionVersions } from './CompanionVersions';
import { hasTaskDefault, optionalChoices, taskDefault } from '../api/optionalModels';
import { ReferenceDialog } from '../reader/ReferenceDialog';
import {
  clearPending,
  pendingMerges,
  rejectedMerge,
  finishMerge,
  forgetMemories,
  hasLegacyMemoryRefusal,
  lastUsed,
  localMemory,
  memoryEvent,
  memoryReport,
  memorySettings,
  mergeReceipt,
  restoreMemory,
  saveLocalMemory,
  saveMemorySettings,
  settingsKey,
  similarMemoryPairs,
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
const defaults = '只选我明确表达的长期阅读偏好、回答风格和语言偏好、学习目标、反复遇到的困难，以及对旧偏好的明确更正。';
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

export function AutomaticMemory({ expanded = false }: { expanded?: boolean } = {}) {
  useMemoryChanges();
  const { values, set, saved, merge } = useAiSettings(settingsKey(), memorySettings);
  const [status, show] = useState('');
  const services = useQuery({ queryKey: ['servicesConfig'], queryFn: () => api.getServicesConfig() });
  const models = optionalChoices(services.data, 'memory');
  const shared = hasTaskDefault(services.data, 'memory') || values.route === 'default' || !values.route;
  const current = shared ? taskDefault(services.data, 'memory') : models.find((m) => m.route === values.route);
  const report = memoryReport();
  const active = memorySettings();
  return (
    <section className="anx-panel p-4">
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
            try {
              const before = memorySettings();
              const next = merge({
                ...values,
                ...(shared && { route: 'default', effort: 'auto' }),
                rules: values.rules.trim(),
              });
              if (next.enabled !== before.enabled || next.attachAll !== before.attachAll) next.scope = 'global';
              saveMemorySettings(next);
              saved();
              await cloudState.flush();
            } catch {
              show('未能保存设置，请重新连接云库后核对。');
              return;
            }
            try {
              await stopPendingMemory();
              show('已保存记忆设置');
            } catch {
              show('设置已保存，但未能确认旧的提取是否已停止。请检查最近的记忆。');
            }
          }}
        >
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
          <p className="font-medium">提取模型 · {current?.label ?? '未配置或不可用'}</p>
          <p>
            配置后，回答结束时会在后台向提取模型发送本轮候选原句和筛选规则，可能收费。
            每轮最多选三条。附图、附带选文、重试和 @AI 不提取。
          </p>
          <p>云库会跳过重复内容。明确更正偏好时，可更新未手动修改的自动记忆。</p>
          <label>
            自动记忆规则
            <textarea
              className={field}
              rows={4}
              maxLength={1000}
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
          {status && <span role="status">{status}</span>}
        </form>
        {active.enabled && active.attachAll && <MemoryPreview />}
        {report.time && (
          <p className="mt-2 text-sm" role="status">
            上次检查 · {new Date(report.time).toLocaleString()} · {report.status}
          </p>
        )}
        <p className="text-sm">
          当前云库记录的调用 {report.calls} · 输入 {report.inputTokens ?? '未知'} · 输出{' '}
          {report.outputTokens ?? '未知'} · 缓存命中 {report.cacheReadTokens ?? '未知'}
        </p>
      </details>
    </section>
  );
}

type Editing = { items: MemoryItem[]; text: string; tags: string; source: string; paused: boolean };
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
  const embedded = useNativeHost();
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
  const used = sessionId ? lastUsed(sessionId, messageId) : [];
  const [selected, select] = useState<MemoryItem[]>([]);
  const [busy, working] = useState(false);
  const [error, warn] = useState('');
  const list = (query.data?.items ?? [])
    .filter((m) => {
      const local = localMemory(m.id);
      return (
        ((!focused && !usedOnly) || used.includes(m.id)) &&
        (filter === 'all' || (filter === 'paused') === !!local.paused) &&
        [m.data.text, ...m.data.tags, local.source ?? '', local.automatic ? '自动记忆' : '',
          ...(m.conflictVersions ?? []).flatMap(({ data }) => data ? [data.text, ...data.tags] : []),
        ].some((s) =>
          s.toLowerCase().includes(term.trim().toLowerCase()),
        )
      );
    })
    .sort((a, b) => Number(b.id) - Number(a.id));
  const suggestions = useMemo(
    () => (!focused && !busy ? similarMemoryPairs(query.data?.items ?? []) : []),
    [busy, focused, query.data?.items],
  );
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
      warn(e instanceof Error ? e.message : '保存失败，请刷新后核对。');
    } finally {
      working(false);
      void client.invalidateQueries({ queryKey: ['readingData', 'memories'] });
    }
  };
  function start(items: MemoryItem[]) {
    const first = items.length === 1 ? localMemory(items[0].id) : undefined;
    setEdit({
      items,
      text: items.map((m) => m.data.text).join('\n'),
      tags: [...new Set(items.flatMap((m) => m.data.tags))].join(', '),
      source: first?.source ?? (items.length > 1 ? '手动合并' : items.length ? '' : '手动添加'),
      paused: items.some((m) => localMemory(m.id).paused),
    });
    warn('');
  }
  async function save(form: Editing) {
    const scope = settingsKey();
    const id = form.items.length === 1 ? form.items[0].id : createId();
    const sources = [...new Map(
      form.items.flatMap((item) => item.data.sources ?? []).map((source) => [
        JSON.stringify([source.sessionId, source.messageId]), source,
      ]),
    ).values()];
    const data = {
      text: form.text.trim(),
      tags: [
        ...new Set(
          form.tags
            .split(/[,，]/)
            .map((s) => s.trim())
            .filter(Boolean),
        ),
      ],
      ...(sources.length && { sources }),
    };
    const local = { ...localMemory(id), paused: form.paused, source: form.source.trim() };
    if (form.items.length > 1) {
      const receipt = mergeReceipt(form.items, local);
      await cloudState.flush();
      if (settingsKey() !== scope) return;
      try {
        const result = await writeMemories([
          { id, data },
          ...form.items.map((m) => ({ id: m.id, revision: m.revision, data: null })),
        ]);
        if (settingsKey() === scope) finishMerge(id, receipt, result.revisions);
      } catch (error) {
        rejectedMerge(receipt, error);
        throw error;
      }
    } else {
      await writeMemories([{ id, data, revision: form.items[0]?.revision }]);
      if (settingsKey() === scope) saveLocalMemory(id, local);
    }
  }
  const pause = (items: MemoryItem[], paused: boolean) =>
    void run(async () => {
      for (const m of items) saveLocalMemory(m.id, { ...localMemory(m.id), paused });
    });
  const forget = (items: MemoryItem[]) => {
    if (
      !window.confirm(
        '从当前云库忘记下列记忆？同步这些记忆的设备也会移除它们。合并前的记录一并删除，已有的对话和笔记保留。\n\n' +
          items.map((m) => m.data.text).join('\n\n'),
      )
    )
      return;
    void run(async () => {
      const scope = settingsKey();
      await writeMemories(items.map((m) => ({ id: m.id, data: null, revision: m.revision })));
      if (settingsKey() === scope) forgetMemories(items.map((m) => m.id));
    });
  };
  return (
    <fieldset disabled={busy} className="min-w-0 space-y-3 text-sm [overflow-wrap:anywhere]">
      <p>
        {focused
          ? '这里显示本轮选用的记忆在当前云库中的最新内容。修改不会改变已发出的内容，下次发问以云库的记忆设置为准。'
          : '正文、标签、来源、暂停状态和合并前的原文保存在当前云库。开启记忆时，每轮对话都会附带全部生效的记忆。暂停和冲突中的记忆不发送。'}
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
      {suggestions.map(({ automatic, existing }) => (
        <aside className="space-y-2 rounded-xl border border-[var(--anx-outline-variant)] p-3" key={automatic.id + ':' + existing.id}>
          <p className="font-medium">自动候选与现有记忆可能表达相近偏好</p>
          <p>自动候选：{automatic.data.text}</p>
          <p>现有记忆：{existing.data.text}</p>
          <p className="text-xs opacity-80">这两条尚未合并。核对后可手动合并，也可以撤回合并。</p>
          <button
            type="button"
            className={button}
            onClick={() => {
              search('');
              choose('all');
              select([automatic, existing]);
            }}
          >
            选择两条以核对
          </button>
        </aside>
      ))}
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
        {!focused && sessionId && (used.length > 0 || usedOnly) && (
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
        {['全部', '已启用', '已暂停'].map((label, i) => {
          const flag = ['all', 'enabled', 'paused'][i];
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
          <label>
            记忆内容（{edit.text.length}/500）
            <textarea
              className={field}
              rows={4}
              maxLength={500}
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
              maxLength={200}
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
            <button className={button} disabled={!edit.text.trim() || edit.text.length > 500}>
              {edit.items.length > 1 ? '确认合并' : '保存记忆'}
            </button>
            <button className={button} type="button" onClick={() => setEdit(undefined)}>
              取消编辑
            </button>
          </div>
        </form>
      )}
      {error && <p role="alert">{error}</p>}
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
        const source = local.session && '/ai?session=' + encodeURIComponent(local.session);
        const originals = local.originals;
        const date = new Date(Number(m.id) / 1000);
        return (
          <article className="space-y-1 rounded-xl border p-3" key={m.id}>
            <label className="flex items-start gap-2 whitespace-pre-wrap">
              <input
                type="checkbox"
                className="mt-1 shrink-0"
                disabled={!!edit || m.hasConflict || !m.revision}
                checked={selected.some((s) => s.id === m.id)}
                onChange={(e) =>
                  select(e.target.checked ? [...selected, m] : selected.filter((s) => s.id !== m.id))
                }
              />
              {m.data.text}
            </label>
            <small>
              {[
                m.hasConflict ? '待核对' : local.paused ? '已暂停' : '已启用',
                local.automatic || sourceLinks.length ? '自动记忆' : '',
                local.source === '自动记忆' ? '' : local.source,
                date.toLocaleDateString(),
                ...m.data.tags,
              ]
                .filter(Boolean)
                .join(' · ')}
            </small>
            {sourceLinks.map((item: MemorySource) => {
              const href = '/ai?session=' + encodeURIComponent(item.sessionId) +
                '&message=' + encodeURIComponent(item.messageId);
              return embedded ? (
                <Link key={item.sessionId + ':' + item.messageId} className="ml-1 underline" to={href} onClick={onOpenSource}>
                  来源提问
                </Link>
              ) : (
                <a key={item.sessionId + ':' + item.messageId} className="ml-1 underline" href={href}>
                  来源提问
                </a>
              );
            })}
            {source && (embedded ? (
              <Link className="ml-1 underline" to={source} onClick={onOpenSource}>
                来源会话
              </Link>
            ) : (
              <a className="ml-1 underline" href={source}>来源会话</a>
            ))}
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
                  {!focused && originals?.length && (
                    <button
                      type="button"
                      className={button}
                      onClick={() => {
                        if (
                          window.confirm(
                            '撤回合并将移除当前合并内容并恢复下列原文。\n\n' +
                              originals.map((o) => o.data.text).join('\n\n'),
                          )
                        )
                          void run(() => restoreMemory(m));
                      }}
                    >
                      撤回合并
                    </button>
                  )}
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

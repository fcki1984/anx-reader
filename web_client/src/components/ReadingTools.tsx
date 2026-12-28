import { SemanticTool } from './SemanticIndex';
import { AgentModelSelect } from './AgentModelSelect';
import { optionalChoices } from '../api/optionalModels';
import { useEffect, useMemo, useState } from 'react';
import { localMemory, memoryModels, memorySettings } from '../api/personalMemory';
import { useMemoryChanges } from './PersonalMemory';
import { useQuery } from '@tanstack/react-query';
import { api } from '../api/client';
import type { CloudServicesConfig } from '../api/types';
import { lookupTools, proposalTools, missingContext, type Grant, type ToolPermissions } from './ToolPermissions';
import { TurnSkills } from './SkillChoices';
import { OtherBookTools, type OtherBook } from './OtherBookTools';

export const builtinRoles = {
  companion: '默认伴读',
  scholar: '学者精读',
  feynman: '费曼讲解',
  critical: '多问我一步',
  language_tutor: '外语私教',
};

const toolNames = new Map([...lookupTools, ...proposalTools].map(([key, label]) => [key, label]));
export function toolName(key: string) {
  return toolNames.get(key) ?? ({
    discover_tools: '查找已授权工具', tool_search: '查找已授权工具',
    query_tags: '查询标签', read_chapter: '读取章节或页面',
    search_notes: '检索标注', notes_search: '检索标注',
    search_book: '检索书中原文', book_content_search: '检索书中原文',
    search_web: '联网检索', web_search: '联网检索',
    render_visualization: '生成交互视图', load_reading_skill: '加载阅读技能',
  } as Record<string, string>)[key] ?? '其他工具';
}

export interface TurnOptions {
  /** Local authorization checked at dispatch, after asynchronous preparation. */
  verifyTools?: (sessionId?: string) => boolean;
  otherBooks?: OtherBook[];
  otherBookAgent?: string;
  skillIds?: string[];
  grants?: string[];
  additionalMemories?: { id: string; text: string }[];
  useSkills?: boolean;
  searchBook?: boolean;
  searchNotes?: boolean;
  discussionGrant?: string;
  replyGrant?: string;
  webSearch?: string;
  webAgent?: string;
  semanticModel?: string;
  bookAgent?: string;
  bookTrail?: string;
  webTrail?: string;
  memoryAgent?: string;
  memoryEffort?: string;
  memory?: { id: string; text: string };
}

// A new local choice starts a separate search trail, even after reselecting
// the same agent. getRandomValues is available on plain LAN HTTP as well.
const freshTrail = () => Array.from(crypto.getRandomValues(new Uint8Array(16)),
  byte => byte.toString(16).padStart(2, '0')).join('');

// A saved conversation is not a lasting grant. Bind each web turn to the
// service and agent the reader chose here, before committing their question.
export function conversationTools(options: TurnOptions, config?: CloudServicesConfig) {
  const { webSearch, webAgent, bookAgent, otherBookAgent, bookTrail, webTrail, ...local } = options;
  const agents = memoryModels(config?.ai?.providers ?? []);
  const book = options.searchBook && bookAgent ? agents.find((m) => m.route === bookAgent) : undefined;
  if (options.searchBook && bookAgent && !book)
    return '书内检索子代理模型或地址已变化，请重新选择或改为直接查原文。';
  const route = options.otherBooks?.some((b) => b.passages) && otherBookAgent;
  const extra = route ? agents.find((m) => m.route === route) : undefined;
  if (route && !extra)
    return '另选书籍的检索子代理模型或地址已变化，请重新选择或改为直接查原文。';
  const other = {
    ...local, bookAgent: book?.id, bookTarget: book?.target, bookTrail: book && bookTrail,
    ...(extra && { otherBookAgent: extra.id, otherBookTarget: extra.target }),
  };
  if (!webSearch) return other;
  if (webSearch !== config?.search?.baseUrl)
    return '联网搜索服务已变化，请关闭联网搜索后重新授权。';
  if (!webAgent) return '请先选择联网搜索子代理模型，或关闭联网搜索后继续对话。';
  const agent = agents.find((model) => model.route === webAgent);
  if (!agent) return '联网搜索子代理模型或地址已变化，请重新选择或关闭联网搜索。';
  return { ...other, webSearch, webAgent: agent.id, webTarget: agent.target, webTrail };
}

export function ReadingTools({
  permissions,
  options,
  change,
  hasBook,
  notesScope = false,
  bookKey,
  disabled,
  conversation = false,
  format,
  hasLocation = false,
}: {
  permissions: ToolPermissions;
  conversation?: boolean;
  format?: string;
  hasLocation?: boolean;
  options: TurnOptions;
  change: (options: TurnOptions) => void;
  hasBook: boolean;
  notesScope?: boolean;
  bookKey?: string;
  disabled: boolean;
}) {
  const [open, setOpen] = useState(false);
  useMemoryChanges();
  const automatic = memorySettings();
  const remembered =
    conversation &&
    options.memoryAgent !== 'off' &&
    (options.memoryAgent ?? (automatic.enabled ? automatic.route : ''));
  const paused = (item: { id: string }) => !!localMemory(item.id).paused;
  useEffect(() => {
    if ((options.memory && paused(options.memory)) || options.additionalMemories?.some(paused)) {
      change({ ...options, memory: undefined, additionalMemories: undefined });
    }
  });
  const memories = useQuery({
    queryKey: ['readingData', 'memories'],
    queryFn: () => api.listReadingData<{ text: string }>('memories'),
    enabled: open,
  });
  const providers = useQuery({
    queryKey: ['servicesConfig'],
    queryFn: () => api.getServicesConfig(),
    enabled: conversation && (open || !!options.webSearch || !!options.bookAgent || !!options.otherBookAgent),
  });
  const memoryOptions = useMemo(() => optionalChoices(providers.data, 'memory'), [providers.data]);
  const prepared = conversation && options.webSearch ? conversationTools(options, providers.data) : null;
  const webIssue = typeof prepared === 'string' ? prepared : null;
  const grants = options.grants ?? [];
  const controls = (tools: Grant[]) =>
    tools.map(([id, label, scope, hint]) => {
      const reason = permissions.blocked(id) ? '已在浏览器设置中禁用'
        : missingContext(scope, { book: hasBook, location: hasLocation, format });
      return (
        <label key={id} className="flex items-start gap-2 py-1">
          <input
            className="mt-1"
            type="checkbox"
            aria-label={label}
            disabled={!!reason || permissions.allOff}
            checked={grants.includes(id)}
            onChange={(e) => {
              const next = e.target.checked ? [...grants, id] : grants.filter((g) => g !== id);
              change({
                ...options,
                grants: next,
                additionalMemories: next.includes('personal_memory') ? options.additionalMemories : undefined,
              });
            }}
          />
          <span>{label}{(reason || hint) && <small className="block opacity-75">{reason || hint}</small>}</span>
        </label>
      );
    });
  const selected = [
    permissions.allOff && '工具与技能已停用',
    grants.length ? grants.length + ' 项授权' : '',
    options.webSearch && (webIssue ? '需配置联网子代理' : '联网子代理'),
    remembered && '自动记忆',
    options.bookAgent && hasBook && '检索子代理',
    options.useSkills && '技能',
    hasBook && options.searchBook && (options.semanticModel ? '混合检索' : '查本书'),
    hasBook && options.searchNotes && '查标注',
    options.otherBooks?.length && '本轮另选 ' + options.otherBooks.length + ' 本' +
      (options.otherBooks.some((b) => b.semanticModel) ? ' · 含混合检索' : '') +
      (options.otherBookAgent ? ' · 检索子代理' : ''),
    bookKey &&
      options.discussionGrant === bookKey &&
      (options.replyGrant === bookKey ? '本轮含想法和 AI 回复' : '本轮含我的想法'),
    options.memory && '记忆',
  ]
    .filter(Boolean)
    .join(' · ');
  return (
    <details
      className={'min-w-0 max-w-full text-sm' + (open && conversation ? ' basis-full' : '')}
      open={open}
      onToggle={(e) => setOpen(e.currentTarget.open)}
    >
      <summary className="cursor-pointer rounded-lg px-2 py-1" style={{ color: 'var(--anx-primary)' }}>
        {selected || '工具与记忆'}
      </summary>
      <fieldset
        disabled={disabled}
        className={'grid min-w-0 max-w-[min(100%,32rem)] grid-cols-1 gap-2 rounded-xl p-3' +
          (conversation ? '' : ' max-h-[50dvh] overflow-auto overscroll-contain')}
        style={{ background: 'var(--anx-surface)' }}
      >
        {conversation && (
          <>
            {permissions.controls}
            <details>
              <summary className="cursor-pointer">允许读取</summary>
              {controls(lookupTools)}
            </details>
            <details>
              <summary className="cursor-pointer">允许提出修改</summary>
              <small>逐条预览后确认。整理书架可整批确认或取消。读取书架和标签须另行允许。</small>
              {controls(proposalTools)}
            </details>
            {controls([['render_visualization', '交互图表与演示']])}
          </>
        )}
        <label>
          <input
            type="checkbox"
            disabled={permissions.allOff || permissions.blocked('load_reading_skill')}
            checked={!!options.useSkills}
            onChange={(e) => change({ ...options, useSkills: e.target.checked })}
          />{' '}
          允许按需调用阅读技能
          {permissions.blocked('load_reading_skill') && '（浏览器已禁用）'}
        </label>
        {open && options.useSkills && <TurnSkills ids={options.skillIds}
          change={skillIds => change({ ...options, skillIds })} />}
        {hasBook && (
          <label>
            <input
              type="checkbox"
              disabled={permissions.allOff || permissions.blocked('search_book')}
              checked={!!options.searchBook}
              onChange={(e) =>
                change({
                  ...options,
                  searchBook: e.target.checked,
                  semanticModel: e.target.checked ? options.semanticModel : undefined,
                  bookAgent: e.target.checked ? options.bookAgent : undefined,
                })
              }
            />{' '}
            允许模型自行在这本书里查原文
            {permissions.blocked('search_book') && '（浏览器已禁用）'}
          </label>
        )}
        {hasBook && (
          <label>
            <input
              type="checkbox"
              disabled={permissions.allOff || permissions.blocked('search_notes')}
              checked={!!options.searchNotes}
              onChange={(e) =>
                change({
                  ...options,
                  searchNotes: e.target.checked,
                  discussionGrant: undefined,
                  replyGrant: undefined,
                })
              }
            />{' '}
            允许模型自行查本书标注和书签
            {permissions.blocked('search_notes') && '（浏览器已禁用）'}
          </label>
        )}
        {open && conversation && !permissions.allOff &&
          <OtherBookTools current={bookKey} selected={options.otherBooks ?? []} blocked={permissions.blocked}
            config={providers.data}
            agent={options.otherBookAgent}
            changeAgent={(otherBookAgent) => change({ ...options, otherBookAgent })}
            change={(otherBooks) => {
              const originals = otherBooks.filter((b) => b.passages);
              // Never extend a previous agent grant to a newly added edition.
              const keep = originals.length > 0 && originals.every((b) =>
                options.otherBooks?.some((prev) => prev.passages && prev.bookKey === b.bookKey && prev.fileSha256 === b.fileSha256));
              change({ ...options, otherBooks, otherBookAgent: keep ? options.otherBookAgent : undefined });
            }} />}
        {hasBook && bookKey && (notesScope || options.searchNotes) && (
          <fieldset className="space-y-2 pl-4">
            <label className="block">
              <input
                type="checkbox"
                checked={options.discussionGrant === bookKey}
                onChange={(e) =>
                  change({
                    ...options,
                    discussionGrant: e.target.checked ? bookKey : undefined,
                    replyGrant: undefined,
                  })
                }
              />{' '}
              本轮也允许查本书想法
            </label>
            {options.discussionGrant === bookKey && (
              <label className="block">
                <input
                  type="checkbox"
                  checked={options.replyGrant === bookKey}
                  onChange={(e) => change({ ...options, replyGrant: e.target.checked ? bookKey : undefined })}
                />{' '}
                本轮同时允许查 AI 回复
              </label>
            )}
            <small className="block">检索到的内容会发送给本轮模型，下一轮自动关闭。</small>
          </fieldset>
        )}
        {conversation && (providers.data?.search?.baseUrl || options.webSearch) && (
          <>
            <label>
              <input
                type="checkbox"
                disabled={permissions.allOff || permissions.blocked('search_web')}
                checked={!!options.webSearch}
                onChange={(e) =>
                  change({
                    ...options,
                    webSearch: e.target.checked ? providers.data?.search?.baseUrl : undefined,
                    webTrail: e.target.checked ? freshTrail() : undefined,
                  })
                }
              />{' '}
              允许联网搜索
              {permissions.blocked('search_web') && '（浏览器已禁用）'}
            </label>
            <AgentModelSelect
              task="webAgent"
              config={providers.data}
              value={options.webAgent}
              change={(webAgent) => change({ ...options, webAgent,
                webTrail: webAgent && options.webSearch ? freshTrail() : undefined })}
            />
            {webIssue && (
              <small role="alert">
                {!options.webAgent && options.webSearch === providers.data?.search?.baseUrl
                  ? '选择子代理后才能联网，主模型不会代查网页。'
                  : webIssue}
              </small>
            )}
            <small className="block break-all">
              {options.webSearch
                ? '本对话的搜索词会提交到 ' + options.webSearch
                : '选择模型不会自动允许联网。'}
            </small>
          </>
        )}
        {conversation && hasBook && bookKey && options.searchBook && (
          <SemanticTool bookKey={bookKey} value={options.semanticModel}
            change={(semanticModel) => change({ ...options, semanticModel })} />
        )}
        {conversation && hasBook && options.searchBook && (
          <AgentModelSelect
            task="bookAgent"
            config={providers.data}
            value={options.bookAgent}
            change={(bookAgent) => change({ ...options, bookAgent, bookTrail: bookAgent ? freshTrail() : undefined })}
          />
        )}
        {conversation && (
          <label>
            自动记忆
            <select
              className="mt-1 w-full rounded-lg border p-2"
              value={options.memoryAgent ?? ''}
              onChange={(e) => change({
                ...options,
                memoryAgent: e.target.value || undefined,
                memoryEffort: memoryOptions.find((m) => m.route === e.target.value)?.effort,
              })}
            >
              <option value="">跟随本机设置 · {automatic.enabled ? '开启' : '关闭'}</option>
              <option value="off">本对话关闭</option>
              {options.memoryAgent &&
                options.memoryAgent !== 'off' &&
                !memoryOptions.some((m) => m.route === options.memoryAgent) && (
                  <option value={options.memoryAgent} disabled>原模型或地址已变化，请重新选择</option>
                )}
              {memoryOptions.map((m) => (
                <option key={m.route} value={m.route}>
                  {m.label}
                </option>
              ))}
            </select>
            {remembered && (
              <small>
                额外调用所选模型，可能产生费用。从我的消息中选择原句保存到云库。附带选文或记忆时跳过。
              </small>
            )}
          </label>
        )}
        <label>
          本轮附带一条记忆
          <select
            className="mt-1 w-full rounded-lg border p-2"
            style={{ background: 'var(--anx-surface-container)' }}
            value={options.memory?.id ?? ''}
            onChange={(e) => {
              const item = memories.data?.items.find(
                (i) => i.id === e.target.value && !i.hasConflict && !paused(i),
              );
              change({
                ...options,
                additionalMemories: undefined,
                memory: item ? { id: item.id, text: item.data.text } : undefined,
              });
            }}
          >
            <option value="">不附带</option>
            {memories.data?.items
              .filter((i) => !paused(i))
              .map((i) => (
                <option key={i.id} value={i.id} disabled={i.hasConflict}>
                  {i.data.text}
                </option>
              ))}
          </select>
        </label>
        {options.memory && <p className="max-h-24 overflow-auto break-words">{options.memory.text}</p>}
        {options.memory && grants.includes('personal_memory') && (
          <details>
            <summary className="cursor-pointer">
              再选记忆一起讨论或合并（已选 {1 + (options.additionalMemories?.length ?? 0)} / 10）
            </summary>
            {memories.data?.items
              .filter((i) => !i.hasConflict && !paused(i) && i.id !== options.memory?.id)
              .map((i) => {
                const others = options.additionalMemories ?? [];
                const checked = others.some((o) => o.id === i.id);
                return (
                  <label key={i.id} className="flex items-start gap-2 break-words py-1">
                    <input
                      type="checkbox"
                      checked={checked}
                      disabled={!checked && others.length >= 9}
                      onChange={(e) => {
                        change({
                          ...options,
                          additionalMemories: e.target.checked
                            ? [...others, { id: i.id, text: i.data.text }]
                            : others.filter((o) => o.id !== i.id),
                        });
                      }}
                    />
                    {i.data.text}
                  </label>
                );
              })}
          </details>
        )}
        <small>选中的记忆随本次请求发送给模型。技能不会额外授予读取、写入或联网权限。</small>
        {conversation && open && (
          <button type="button" className="justify-self-start rounded-lg border px-3 py-1"
            onClick={() => setOpen(false)}>收起工具</button>
        )}
      </fieldset>
    </details>
  );
}

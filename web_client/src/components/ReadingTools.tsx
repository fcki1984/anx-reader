import { useEffect, useState } from 'react';
import { localMemory, memoryModels, memorySettings } from '../api/personalMemory';
import { useMemoryChanges } from './PersonalMemory';
import { useQuery } from '@tanstack/react-query';
import { api } from '../api/client';
import type { CloudServicesConfig } from '../api/types';

export const builtinRoles = {
  companion: '默认伴读',
  scholar: '学者精读',
  feynman: '费曼讲解',
  critical: '多问我一步',
  language_tutor: '外语私教',
};

type Grant = [string, string, ('book' | 'location' | 'epub')?];
const lookupTools: Grant[] = [
  ['calculator', '计算器'],
  ['current_time', '当前时间'],
  ['bookshelf_lookup', '书架和分组'],
  ['reading_history', '阅读时长'],
  ['tags_list', '标签列表'],
  ['books_tags_list', '书籍的标签'],
  ['search_chat_metadata', '对话标题和标签'],
  ['current_reading_metadata', '本书信息和进度', 'book'],
  ['current_book_toc', '本书可读章节', 'book'],
  ['current_chapter_content', '当前位置的章节或页', 'location'],
  ['chapter_content_by_href', '按目录读取指定章节', 'book'],
  ['list_chapter_rules', '分章规则名称', 'epub'],
  ['list_cleanup_rules', '本书替换规则', 'epub'],
];
const proposalTools: Grant[] = [
  ['manage_chats', '整理对话'],
  ['bookshelf_organize', '调整分组'],
  ['apply_book_tags', '调整标签'],
  ['create_book_note', '写笔记'],
  ['companion_catalog', '编辑自定义角色或技能'],
  ['personal_memory', '管理个人记忆'],
  ['chapter_rule', '编辑分章规则', 'epub'],
  ['cleanup_rule', '编辑本书替换规则', 'epub'],
];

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
  grants?: string[];
  providerId?: string;
  model?: string;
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
  memoryAgent?: string;
  memory?: { id: string; text: string };
}

// A saved conversation is not a lasting grant. Bind each web turn to the
// service and agent the reader chose here, before committing their question.
export function conversationTools(options: TurnOptions, config?: CloudServicesConfig) {
  const { webSearch, webAgent, ...other } = options;
  if (!webSearch) return other;
  if (webSearch !== config?.search?.baseUrl)
    return '联网搜索服务已变化，请关闭联网搜索后重新授权。';
  if (!webAgent) return '请先选择联网搜索子代理模型，或关闭联网搜索后继续对话。';
  const agent = memoryModels(config.ai?.providers ?? []).find((model) => model.route === webAgent);
  if (!agent) return '联网搜索子代理模型或地址已变化，请重新选择或关闭联网搜索。';
  const [id, model, url, protocol] = JSON.parse(agent.route);
  return {
    ...other,
    webSearch,
    webAgent: JSON.stringify([id, model]),
    webTarget: JSON.stringify([url, protocol]),
  };
}

export function ReadingTools({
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
    enabled: conversation && (open || !!options.webSearch),
  });
  const models = (providers.data?.ai?.providers ?? []).filter((p) => p.available !== false);
  const agentOptions = memoryModels(models);
  const prepared = conversation && options.webSearch ? conversationTools(options, providers.data) : null;
  const webIssue = typeof prepared === 'string' ? prepared : null;
  const modelOptions = models.flatMap((p) =>
    [...new Set([p.model, ...(p.models ?? [])])].filter(Boolean).map((model) => (
      <option key={JSON.stringify([p.id, model])} value={JSON.stringify([p.id, model])}>
        {p.name} · {model}
      </option>
    )),
  );
  const grants = options.grants ?? [];
  const controls = (tools: Grant[]) =>
    tools.map(([id, label, scope]) => {
      if (
        (scope && !hasBook) ||
        (scope === 'location' && !hasLocation) ||
        (scope === 'epub' && format?.toLowerCase() !== 'epub')
      )
        return null;
      return (
        <label key={id} className="flex items-start gap-2 py-1">
          <input
            className="mt-1"
            type="checkbox"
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
          {label}
        </label>
      );
    });
  const selected = [
    options.model,
    grants.length ? grants.length + ' 项授权' : '',
    options.webSearch && (webIssue ? '需配置联网子代理' : '联网子代理'),
    remembered && '自动记忆',
    options.bookAgent && hasBook && '检索子代理',
    options.useSkills && '技能',
    hasBook && options.searchBook && (options.semanticModel ? '混合检索' : '查本书'),
    hasBook && options.searchNotes && '查标注',
    bookKey &&
      options.discussionGrant === bookKey &&
      (options.replyGrant === bookKey ? '本轮含想法和 AI 回复' : '本轮含我的想法'),
    options.memory && '记忆',
  ]
    .filter(Boolean)
    .join(' · ');
  return (
    <details
      className="min-w-0 max-w-full text-sm"
      open={open}
      onToggle={(e) => setOpen(e.currentTarget.open)}
    >
      <summary className="cursor-pointer rounded-lg px-2 py-1" style={{ color: 'var(--anx-primary)' }}>
        {selected || '工具与记忆'}
      </summary>
      <fieldset
        disabled={disabled}
        className="grid max-h-[50dvh] min-w-0 max-w-[min(80vw,22rem)] grid-cols-1 gap-2 overflow-auto overscroll-contain rounded-xl p-3"
        style={{ background: 'var(--anx-surface)' }}
      >
        {conversation && (
          <>
            {modelOptions.length > 1 && (
              <label>
                本次对话模型
                <select
                  className="mt-1 w-full rounded-lg border p-2"
                  value={options.providerId ? JSON.stringify([options.providerId, options.model]) : ''}
                  onChange={(e) => {
                    const [providerId, model] = e.target.value ? JSON.parse(e.target.value) : [];
                    change({ ...options, providerId, model });
                  }}
                >
                  <option value="">跟随会话场景设置</option>
                  {modelOptions}
                </select>
              </label>
            )}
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
            checked={!!options.useSkills}
            onChange={(e) => change({ ...options, useSkills: e.target.checked })}
          />{' '}
          允许按需调用阅读技能
        </label>
        {hasBook && (
          <label>
            <input
              type="checkbox"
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
          </label>
        )}
        {hasBook && (
          <label>
            <input
              type="checkbox"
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
          </label>
        )}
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
                checked={!!options.webSearch}
                onChange={(e) =>
                  change({
                    ...options,
                    webSearch: e.target.checked ? providers.data?.search?.baseUrl : undefined,
                  })
                }
              />{' '}
              允许联网搜索
            </label>
            <label>
              联网搜索子代理
              <select
                aria-label="联网搜索子代理"
                className="mt-1 w-full rounded-lg border p-2"
                value={options.webAgent ?? ''}
                onChange={(e) => change({ ...options, webAgent: e.target.value || undefined })}
              >
                <option value="">请选择子代理模型</option>
                {options.webAgent && !agentOptions.some((m) => m.route === options.webAgent) && (
                  <option value={options.webAgent} disabled>原模型或地址已变化，请重新选择</option>
                )}
                {agentOptions.map((m) => (
                  <option key={m.route} value={m.route}>{m.label}</option>
                ))}
              </select>
            </label>
            {webIssue && (
              <small role="alert">
                {!options.webAgent && options.webSearch === providers.data?.search?.baseUrl
                  ? '选择子代理后才能联网，主模型不会代查网页。'
                  : webIssue}
              </small>
            )}
            {!agentOptions.length && providers.data && (
              <small>还没有可用模型，请先在设置中配置 AI 供应商。</small>
            )}
            <small className="block break-all">
              {options.webSearch
                ? '本对话的搜索词会提交到 ' + options.webSearch
                : '选择模型不会自动允许联网。'}
            </small>
          </>
        )}
        {conversation &&
          hasBook &&
          options.searchBook &&
          (providers.data?.semanticModel || options.semanticModel) && (
            <label>
              <input
                type="checkbox"
                checked={!!options.semanticModel}
                onChange={(e) =>
                  change({
                    ...options,
                    semanticModel: e.target.checked ? providers.data?.semanticModel : undefined,
                  })
                }
              />{' '}
              同时用云库本机模型检索 · {options.semanticModel || providers.data?.semanticModel}
              <small className="block">
                首次查找时在服务器本地计算本书向量，大书需等待。未勾选时只查关键词。
              </small>
            </label>
          )}
        {conversation && hasBook && options.searchBook && (
          <label>
            书内检索
            <select
              className="mt-1 w-full rounded-lg border p-2"
              value={options.bookAgent ?? ''}
              onChange={(e) => change({ ...options, bookAgent: e.target.value || undefined })}
            >
              <option value="">直接查原文</option>
              {modelOptions}
            </select>
            {options.bookAgent && <small>主模型调用时，子代理仅接收检索词和本书候选段落。</small>}
          </label>
        )}
        {conversation && (
          <label>
            自动记忆
            <select
              className="mt-1 w-full rounded-lg border p-2"
              value={options.memoryAgent ?? ''}
              onChange={(e) => change({ ...options, memoryAgent: e.target.value || undefined })}
            >
              <option value="">跟随本机设置 · {automatic.enabled ? '开启' : '关闭'}</option>
              <option value="off">本对话关闭</option>
              {options.memoryAgent &&
                options.memoryAgent !== 'off' &&
                !agentOptions.some((m) => m.route === options.memoryAgent) && (
                  <option value={options.memoryAgent}>原模型或地址已变化，请重新选择</option>
                )}
              {agentOptions.map((m) => (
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
        <small>工具仅在当前窗口使用。选中的记忆随本次请求发送给模型。</small>
      </fieldset>
    </details>
  );
}

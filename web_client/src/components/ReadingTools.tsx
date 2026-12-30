import { ResolvedSelect } from './ResolvedSelect';
import { ChatSettingsLink } from './ChatSettingsLink';
import { Globe, SlidersHorizontal, Wrench } from 'lucide-react';
import { ChatMenu } from './ChatMenu';
import { SemanticTool } from './SemanticIndex';
import { AgentModelSelect } from './AgentModelSelect';
import { hasTaskDefault, optionalChoices } from '../api/optionalModels';
import { conversationTools } from '../api/conversationTools';
export { conversationTools } from '../api/conversationTools';
import { useEffect, useMemo, useState } from 'react';
import { localMemory, memorySettings } from '../api/personalMemory';
import { useMemoryChanges } from './PersonalMemory';
import { useQuery } from '@tanstack/react-query';
import { api } from '../api/client';
import {
  freshTrail,
  lookupTools,
  proposalTools,
  missingContext,
  type Grant,
  type ToolPermissions,
} from './ToolPermissions';
import { TurnSkills } from './SkillChoices';
import { OtherBookTools, type OtherBook } from './OtherBookTools';

export const builtinRoles = {
  companion: '通用伴读',
  scholar: '学者精读',
  feynman: '费曼讲解',
  critical: '多问我一步',
  language_tutor: '外语私教',
};

const toolNames = new Map([...lookupTools, ...proposalTools].map(([key, label]) => [key, label]));
export function toolName(key: string) {
  return (
    toolNames.get(key) ??
    (
      {
        discover_tools: '查找已授权工具',
        tool_search: '查找已授权工具',
        query_tags: '查询标签',
        read_chapter: '读取章节或页面',
        search_notes: '搜索笔记',
        notes_search: '搜索笔记',
        search_book: '书内搜索',
        book_content_search: '书内搜索',
        search_web: '联网搜索',
        web_search: '联网搜索',
        render_visualization: '交互展示',
        load_reading_skill: '加载阅读技能',
      } as Record<string, string>
    )[key] ??
    '其他工具'
  );
}

export interface TurnOptions {
  /** Conversation authorization checked at dispatch, after asynchronous preparation. */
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
  parameters,
  model,
  associate,
  newForBook,
}: {
  parameters?: React.ReactNode;
  model?: React.ReactNode;
  associate?: () => void;
  newForBook?: boolean;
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
  const [parametersOpen, setParametersOpen] = useState(false);
  useMemoryChanges();
  const automatic = memorySettings();
  const paused = (item: { id: string }) => !!localMemory(item.id).paused;
  useEffect(() => {
    if ((options.memory && paused(options.memory)) || options.additionalMemories?.some(paused)) {
      change({ ...options, memory: undefined, additionalMemories: undefined });
    }
  });
  const memories = useQuery({
    queryKey: ['readingData', 'memories'],
    queryFn: () => api.listReadingData<{ text: string }>('memories'),
    enabled: parametersOpen || (!conversation && open),
  });
  const providers = useQuery({
    queryKey: ['servicesConfig'],
    queryFn: () => api.getServicesConfig(),
    enabled: conversation,
  });
  const memoryOptions = useMemo(() => optionalChoices(providers.data, 'memory'), [providers.data]);
  const defaultMemory = memoryOptions.find((m) => m.isDefault);
  const localMemoryModel =
    hasTaskDefault(providers.data, 'memory') || automatic.route === 'default'
      ? defaultMemory
      : memoryOptions.find((m) => m.route === automatic.route);
  const remembered =
    conversation &&
    (options.memoryAgent === 'default'
      ? !!defaultMemory
      : options.memoryAgent
        ? memoryOptions.some((m) => m.route === options.memoryAgent)
        : automatic.enabled && !!localMemoryModel);
  const localMemoryLabel = !automatic.enabled
    ? '关闭'
    : localMemoryModel
      ? '开启 · ' + localMemoryModel.label
      : '已暂停，模型不可用';
  const memoryLabel = !options.memoryAgent
    ? '云库 · ' + localMemoryLabel
    : options.memoryAgent === 'off'
      ? '本对话关闭'
      : ((options.memoryAgent === 'default'
          ? defaultMemory
          : memoryOptions.find((m) => m.route === options.memoryAgent)
        )?.label ?? '原模型或地址已变化，请重新选择');
  const prepared =
    conversation && options.webSearch
      ? conversationTools({ webSearch: options.webSearch, webAgent: options.webAgent }, providers.data)
      : null;
  const webIssue = typeof prepared === 'string' ? prepared : null;
  const grants = options.grants ?? [];
  const controls = (tools: Grant[]) =>
    tools.map(([id, label, scope, hint]) => {
      const reason = permissions.blocked(id)
        ? '已在云库设置中禁用'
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
          <span>
            {label}
            {(reason || hint) && <small className="block opacity-75">{reason || hint}</small>}
          </span>
        </label>
      );
    });
  const count =
    grants.filter((id) => id !== 'personal_memory').length +
    Number(!!(options.searchBook || options.otherBooks?.some((b) => b.passages))) +
    Number(!!(options.searchNotes || options.otherBooks?.some((b) => b.annotations)));
  const settings = (
    <fieldset className="grid gap-3" disabled={disabled}>
      {parameters}
      <label>
        <input
          type="checkbox"
          disabled={permissions.allOff || permissions.blocked('load_reading_skill')}
          checked={!!options.useSkills}
          onChange={(e) => change({ ...options, useSkills: e.target.checked })}
        />{' '}
        允许按需调用阅读技能
        {permissions.blocked('load_reading_skill') && '（云库已禁用）'}
      </label>
      {(parametersOpen || (!conversation && open)) && options.useSkills && (
        <TurnSkills ids={options.skillIds} change={(skillIds) => change({ ...options, skillIds })} />
      )}
      {conversation && (
        <label>
          自动记忆
          <ResolvedSelect
            aria-label="自动记忆"
            display={memoryLabel}
            className="mt-1 min-h-10 w-full"
            value={options.memoryAgent ?? ''}
            onChange={(e) =>
              change({
                ...options,
                memoryAgent: e.target.value || undefined,
                memoryEffort: memoryOptions.find((m) => m.route === e.target.value)?.effort,
              })
            }
          >
            <option value="">
              跟随云库设置 · {!automatic.enabled ? '关闭' : localMemoryModel ? '开启' : '已暂停'}
            </option>
            {defaultMemory && <option value="default">本对话开启 · 跟随默认</option>}
            <option value="off">本对话关闭</option>
            {options.memoryAgent &&
              options.memoryAgent !== 'off' &&
              !(options.memoryAgent === 'default' && defaultMemory) &&
              !memoryOptions.some((m) => m.route === options.memoryAgent) && (
                <option value={options.memoryAgent} disabled>
                  原模型或地址已变化，请重新选择
                </option>
              )}
            {memoryOptions.map((m) => (
              <option key={m.route} value={m.route}>
                {m.label}
              </option>
            ))}
          </ResolvedSelect>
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
    </fieldset>
  );
  return (
    <>
      <ChatMenu
        label={count ? '工具 · ' + count : '工具'}
        className="anx-tools-picker"
        showLabel={!conversation}
        pressed={count > 0}
        icon={
          <>
            <Wrench className="anx-tools-icon" size={17} />
            {conversation && <span className="anx-tools-count">{count}</span>}
            {conversation && <span className="sr-only">{count ? '工具 · ' + count : '工具'}</span>}
          </>
        }
        onOpen={setOpen}
      >
        <fieldset className="grid gap-2" disabled={disabled}>
          {conversation && !hasBook && (
            <small>
              书内搜索和搜索笔记需先关联书籍。
              <button type="button" className="underline" onClick={associate}>
                {newForBook ? '新开对话并关联书籍' : '关联书籍'}
              </button>
            </small>
          )}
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
              {controls([['render_visualization', '交互展示']])}
            </>
          )}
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
                    bookTrail: e.target.checked ? freshTrail() : undefined,
                    semanticModel: e.target.checked ? options.semanticModel : undefined,
                    bookAgent: e.target.checked ? options.bookAgent : undefined,
                  })
                }
              />{' '}
              书内搜索 · 允许模型自行在这本书里查原文
              {permissions.blocked('search_book') && '（云库已禁用）'}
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
              搜索笔记 · 允许模型自行查本书标注和书签
              {permissions.blocked('search_notes') && '（云库已禁用）'}
            </label>
          )}
          {open && conversation && !permissions.allOff && (
            <OtherBookTools
              current={bookKey}
              selected={options.otherBooks ?? []}
              blocked={permissions.blocked}
              config={providers.data}
              agent={options.otherBookAgent}
              changeAgent={(otherBookAgent) => change({ ...options, otherBookAgent })}
              change={(otherBooks) => {
                const originals = otherBooks.filter((b) => b.passages);
                // Never extend a previous agent grant to a newly added edition.
                const keep =
                  originals.length > 0 &&
                  originals.every((b) =>
                    options.otherBooks?.some(
                      (prev) =>
                        prev.passages && prev.bookKey === b.bookKey && prev.fileSha256 === b.fileSha256,
                    ),
                  );
                change({ ...options, otherBooks, otherBookAgent: keep ? options.otherBookAgent : undefined });
              }}
            />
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
                    onChange={(e) =>
                      change({ ...options, replyGrant: e.target.checked ? bookKey : undefined })
                    }
                  />{' '}
                  本轮同时允许查 AI 回复
                </label>
              )}
              <small className="block">检索到的内容会发送给本轮模型，下一轮自动关闭。</small>
            </fieldset>
          )}
          {conversation && hasBook && bookKey && options.searchBook && (
            <SemanticTool
              bookKey={bookKey}
              value={options.semanticModel}
              change={(semanticModel) => change({ ...options, semanticModel })}
            />
          )}
          {conversation && hasBook && options.searchBook && (
            <AgentModelSelect
              task="bookAgent"
              config={providers.data}
              value={options.bookAgent}
              change={(bookAgent) => change({ ...options, bookAgent, bookTrail: freshTrail() })}
            />
          )}
        </fieldset>
        {!conversation && settings}
      </ChatMenu>
      {conversation && (
        <ChatMenu
          className="anx-web-picker"
          label="联网搜索"
          pressed={!!options.webSearch}
          icon={<Globe size={17} />}
        >
          <fieldset className="grid gap-2" disabled={disabled}>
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
                  {permissions.blocked('search_web') && '（云库已禁用）'}
                </label>
                <AgentModelSelect
                  task="webAgent"
                  config={providers.data}
                  value={options.webAgent}
                  change={(webAgent) =>
                    change({ ...options, webAgent, webTrail: options.webSearch ? freshTrail() : undefined })
                  }
                />
                {webIssue && <small role="alert">{webIssue}</small>}
                <small className="block break-all">
                  {options.webSearch
                    ? '仅此对话允许联网，重新打开仍有效。搜索词会提交到 ' + options.webSearch
                    : '选择模型不会自动允许联网。'}
                </small>
              </>
            )}

            {!providers.data?.search?.baseUrl && !options.webSearch && (
              <ChatSettingsLink item="search">配置联网搜索（Tavily）</ChatSettingsLink>
            )}
            {webIssue && options.webAgent && (
              <ChatSettingsLink item="webAgent">配置联网搜索子代理</ChatSettingsLink>
            )}
          </fieldset>
        </ChatMenu>
      )}
      {model}
      {conversation && (
        <ChatMenu
          className="anx-parameters-picker"
          label="对话参数"
          icon={<SlidersHorizontal size={17} />}
          onOpen={setParametersOpen}
          pressed={!!(options.useSkills || options.memory || remembered)}
        >
          {settings}
        </ChatMenu>
      )}
    </>
  );
}

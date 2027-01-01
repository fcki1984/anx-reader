import { ChatSettingsLink } from './ChatSettingsLink';
import { Globe, SlidersHorizontal, Wrench } from 'lucide-react';
import { ChatMenu } from './ChatMenu';
import { conversationTools } from '../api/conversationTools';
import { sameSearchTarget, searchEndpoint } from '../api/searchEndpoint';
export { conversationTools, turnSearch } from '../api/conversationTools';
import { useState } from 'react';
import { useQuery } from '@tanstack/react-query';
import { api } from '../api/client';
import {
  otherTools,
  lookupTools,
  proposalTools,
  missingContext,
  ToolGroups,
  ToolLabel,
  type Grant,
  type ToolPermissions,
} from './ToolPermissions';
import { TurnSkills } from './SkillChoices';
import type { OtherBook } from './OtherBookTools';

export const builtinRoles = {
  companion: '通用伴读',
  scholar: '学者精读',
  feynman: '费曼讲解',
  critical: '多问我一步',
  language_tutor: '外语私教',
};

export function customRoleName(name?: string) {
  // A user can also name a role after the disambiguated label itself.
  return name && (name.endsWith('（自定义）') || name === '跟随默认' || Object.values(builtinRoles).includes(name))
    ? name + '（自定义）'
    : name;
}

const toolNames = new Map([...lookupTools, ...proposalTools].map(([key, label]) => [key, label]));
export function toolName(key: string) {
  return (
    toolNames.get(key) ??
    (
      {
        discover_tools: '旧版工具查询',
        tool_search: '旧版工具查询',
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
  skillIds?: string[];
  grants?: string[];
  useSkills?: boolean;
  searchBook?: boolean;
  searchNotes?: boolean;
  webSearch?: string;
  bookTrail?: string;
  webTrail?: string;
}

export function ReadingTools({
  permissions,
  options,
  change,
  hasBook,
  library = false,
  disabled,
  format,
  hasLocation = false,
  parameters,
  model,
}: {
  parameters?: React.ReactNode;
  model?: React.ReactNode;
  permissions: ToolPermissions;
  format?: string;
  hasLocation?: boolean;
  options: TurnOptions;
  change: (options: TurnOptions) => void;
  hasBook: boolean;
  bookKey?: string;
  library?: boolean;
  disabled: boolean;
}) {
  const [parametersOpen, setParametersOpen] = useState(false);
  const providers = useQuery({
    queryKey: ['servicesConfig'],
    queryFn: () => api.getServicesConfig(),
  });
  const webEnabled = options.webSearch !== undefined;
  const prepared =
    webEnabled && providers.data
      ? conversationTools({ webSearch: options.webSearch }, providers.data)
      : null;
  const webIssue = typeof prepared === 'string' ? prepared : null;
  const grants = options.grants ?? [];
  const field = (tool: Grant) => {
    const [id, label, scope, hint] = tool;
    const reason = permissions.blocked(id)
      ? '已在云库设置中禁用'
      : missingContext(scope, { book: hasBook, location: hasLocation, format });
    return (
      <label key={id} className="flex min-h-9 items-start gap-2 py-1.5">
        <input
          className="mt-1"
          type="checkbox"
          aria-label={label}
          disabled={!!reason || permissions.allOff}
          checked={grants.includes(id)}
          onChange={(e) => {
            const next = e.target.checked ? [...grants, id] : grants.filter((g) => g !== id);
            change({ ...options, grants: next });
          }}
        />
        <span>
          <ToolLabel tool={tool} />
          {(reason || hint) && <small className="block opacity-75">{reason || hint}</small>}
        </span>
      </label>
    );
  };
  const count =
    grants.filter((id) => id !== 'personal_memory').length +
    Number(!!options.searchBook) +
    Number(!!options.searchNotes);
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
      {parametersOpen && options.useSkills && (
        <TurnSkills ids={options.skillIds} change={(skillIds) => change({ ...options, skillIds })} />
      )}
      <small>技能不会额外授予读取、写入或联网权限。</small>
    </fieldset>
  );
  const permission = (id: 'search_book' | 'search_notes') => {
    const [, name, , hint] = otherTools.find(([key]) => key === id)!;
    const field = id === 'search_book' ? 'searchBook' : 'searchNotes';
    return (
      <label className="flex items-start gap-2 py-1">
        <input
          className="mt-1"
          type="checkbox"
          aria-label={name}
          disabled={permissions.allOff || permissions.blocked(id)}
          checked={!!options[field]}
          onChange={(e) => change({ ...options, [field]: e.target.checked })}
        />
        <span>
          {name}
          {permissions.blocked(id) && '（云库已禁用）'}
          <small className="block opacity-75">{hint}</small>
        </span>
      </label>
    );
  };
  const search = (
    <>
      {permission('search_book')}
      {!hasBook && !library && !options.otherBooks?.length && (
        <small>尚未选书。点「＋」选书，或在「对话参数」中选择全库。</small>
      )}
    </>
  );
  const notes = permission('search_notes');
  return (
    <>
      <ChatMenu
        label={count ? '工具 · ' + count : '工具'}
        className="anx-tools-picker"
        pressed={count > 0}
        icon={
          <>
            <Wrench className="anx-tools-icon" size={17} />
            <span className="anx-tools-count">{count}</span>
            <span className="sr-only">{count ? '工具 · ' + count : '工具'}</span>
          </>
        }
      >
        <fieldset className="grid gap-2 accent-[var(--anx-primary)]" disabled={disabled}>
          {permissions.controls}
          <small>工具数不含联网、技能和个人记忆。</small>
          <ToolGroups render={field} conversation={{ search, notes, grants }} />
        </fieldset>
      </ChatMenu>
      <ChatMenu className="anx-web-picker" label="联网搜索" pressed={webEnabled} icon={<Globe size={17} />}>
        <fieldset className="grid gap-2 accent-[var(--anx-primary)]" disabled={disabled}>
          <label>
            <input
              type="checkbox"
              disabled={
                permissions.allOff ||
                permissions.blocked('search_web') ||
                (!webEnabled && !providers.data?.search?.baseUrl)
              }
              checked={webEnabled}
              onChange={(e) =>
                change({
                  ...options,
                  webSearch: e.target.checked ? providers.data?.search?.baseUrl : undefined,
                })
              }
            />{' '}
            允许联网搜索
            {permissions.blocked('search_web')
              ? '（云库已禁用）'
              : permissions.allOff
                ? '（本对话已关闭工具）'
                : ''}
          </label>
          {!permissions.blocked('search_web') && (
            <>
              <small>
                {permissions.web.inherited ? '跟随云库默认' : '已单独设置本对话 · 云库默认'}
                {permissions.web.defaultEnabled ? '开启' : '关闭'}
              </small>
              {!permissions.web.inherited && (
                <button
                  type="button"
                  className="justify-self-start rounded-lg border px-2 py-1"
                  onClick={permissions.web.reset}
                >
                  恢复云库默认
                </button>
              )}
              {webIssue && <small role="alert">{webIssue}</small>}
              {!providers.data?.search?.baseUrl ? (
                <ChatSettingsLink item="search">配置联网搜索服务</ChatSettingsLink>
              ) : webIssue && sameSearchTarget(options.webSearch, providers.data.search.baseUrl) ? (
                <ChatSettingsLink item="webAgent">设置联网搜索执行方式</ChatSettingsLink>
              ) : (
                <small className="block break-all">搜索词会发送到 {searchEndpoint(providers.data.search.baseUrl)}</small>
              )}
            </>
          )}
        </fieldset>
      </ChatMenu>
      {model}
      <ChatMenu
        className="anx-parameters-picker"
        label="对话参数"
        icon={<SlidersHorizontal size={17} />}
        onOpen={setParametersOpen}
        pressed={!!options.useSkills}
      >
        {settings}
      </ChatMenu>
    </>
  );
}

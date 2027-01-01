import { memo, useEffect, useState, type ReactNode } from 'react';
import { Link, useLocation } from 'react-router-dom';
import { chatParams } from './conversationSearch';
import { ChevronRight } from 'lucide-react';
import type { ChatToolSource, ToolReceipt, ToolSource } from '../api/types';
import { nativeExternalLink } from '../nativeHost';
import { toolName } from './ReadingTools';
import { customSkillName, skillLabel } from './SkillChoices';
import { proposalTools } from './ToolPermissions';

const searchKinds = new Map([
  ['search_book', '正文'],
  ['book_content_search', '正文'],
  ['search_notes', '笔记'],
  ['notes_search', '笔记'],
  ['search_chat_messages', '对话正文'],
  ['search_web', '网页'],
  ['web_search', '网页'],
]);

function unavailable(s: ToolReceipt) {
  switch (s.indexStatus) {
    case 'missing':
      return '未建索引';
    case 'stale':
      return '正文已变更，索引已过期';
    case 'empty':
      return '没有可检索的正文';
    case 'failed':
      return '索引处理失败，未检索正文';
    case 'unavailable':
      return '索引暂不可用';
  }
  return s.retrieval === 'none' ? '未检索正文' : undefined;
}

function resultStatus(s: ToolReceipt, live?: boolean) {
  if (s.status === 'failed') return '失败';
  if (s.status === 'skipped') return '未执行';
  if (s.status !== 'success') return s.status === 'pending' && live ? '进行中' : '未确认完成';
  if (s.name === 'search_web' && s.selectionIssue === 'agent_format') return '已保留候选网页';
  if (s.requiresConfirmation) return '等待确认';
  if (s.unreadableSessions) return '部分对话无法读取';
  if (s.pageFallback) return '仅当前页';
  if (s.name === 'read_chapter' && (s.complete === false || s.sharedPage ||
    s.unreadablePages?.length || s.textComplete === false || s.hasMore)) return '仅部分内容';
  if (s.unchanged) return '无需修改';
  if (s.indexStatus === 'limited') return s.returned === 0 ? '可查范围内未找到结果' : '仅检索了部分正文';
  return (
    unavailable(s) ??
    (searchKinds.has(s.name) && s.returned === 0 ? (s.total ? '本次未返回结果' : '未找到结果') : '已完成')
  );
}

function progress(steps: ToolReceipt[]) {
  const count = steps.length;
  const last = steps[count - 1];
  if (count === 1 && resultStatus(last) !== '已完成') {
    return toolName(last.name) + ' · ' + resultStatus(last);
  }
  const failures = steps.filter((s) => s.status === 'failed').length;
  const skipped = steps.filter((s) => s.status === 'skipped' || unavailable(s)).length;
  const empty = steps.filter((s) => !unavailable(s) && searchKinds.has(s.name) && s.returned === 0).length;
  const limited = steps.some((s) => s.indexStatus === 'limited');
  const unfinished = steps.some((s) => s.status === 'pending' || s.status === 'unknown');
  const searches = steps.map((s) => searchKinds.get(s.name));
  if (searches.every(Boolean) && !failures && !skipped && !unfinished) {
    const kinds = [...new Set(searches)];
    const what = kinds.length > 2 ? kinds.slice(0, -1).join('、') + '和' + kinds.at(-1) : kinds.join('和');
    return (
      '已查' +
      what +
      ' · ' +
      count +
      ' 次' +
      (limited ? ' · 仅部分正文' : empty ? ' · ' + empty + ' 次无结果' : '')
    );
  }
  if (count === 1) return toolName(last.name) + ' · 已完成';
  return [
    '工具过程 · ' + count + ' 步',
    !!failures && failures + ' 次失败',
    !!skipped && skipped + ' 次未执行',
    unfinished && '有操作未确认完成',
  ]
    .filter(Boolean)
    .join(' · ');
}

// The timer belongs to a single dispatched call. Text deltas and updated
// receipt arrays must not restart it or close the disclosure.
function PendingCall({ step, previous }: { step: ToolReceipt; previous?: ToolReceipt }) {
  const [slow, setSlow] = useState(false);
  useEffect(() => {
    const timer = window.setTimeout(() => setSlow(true), 10000);
    return () => window.clearTimeout(timer);
  }, []);
  const prior = previous && resultStatus(previous) === '已完成' && searchKinds.get(previous.name);
  const kind = searchKinds.get(step.name);
  const action = kind
    ? '查' + kind
    : step.name === 'calculator'
      ? '计算'
      : step.name === 'current_time'
        ? '查询当前时间'
        : proposalTools.some(([id]) => id === step.name)
          ? '准备「' + toolName(step.name) + '」提议'
          : '调用「' + toolName(step.name) + '」';
  return (
    <>
      {prior && '已查' + prior + ' · '}
      {slow ? '仍在' : '正在'}
      {action}…
    </>
  );
}

function chapterRange(s: ToolReceipt) {
  const range = (first: number, last?: number) =>
    last && last !== first ? first + '–' + last : String(first);
  return [
    s.firstPage && 'PDF 第 ' + range(s.firstPage, s.lastPage) + ' 页' +
      (s.totalPages ? '（共 ' + s.totalPages + ' 页）' : ''),
    s.firstSpine && '正文文件第 ' + range(s.firstSpine, s.lastSpine) + ' 个',
    !s.firstPage && s.name === 'read_chapter' && s.page && '第 ' + s.page + ' 页',
    s.originalPage && '本轮已附原图',
    s.pageFallback && '无可用章节定位，仅取当前页',
    s.sharedPage && '同页有多个章节起点，无法区分页内边界',
    !!s.unreadablePages?.length && '第 ' + s.unreadablePages.join('、') + ' 页未能读取文字',
    s.textComplete === false ? '可提取文字未全部返回' : s.textComplete && '已返回范围内全部可提取文字',
  ].filter(Boolean).join(' · ');
}

function toolSummary(s: ToolReceipt) {
  const view = s.name === 'render_visualization' && s.viewIndex != null && '视图 ' + (s.viewIndex + 1);
  if (s.status === 'failed' || s.status === 'skipped') {
    const source = s.code?.startsWith('search_') ? '搜索服务' :
      s.code?.startsWith('agent_') || s.executor === 'agent' ? '检索子代理' : '';
    return [view, source, s.message, s.code].filter(Boolean).join(' · ');
  }
  if (s.status !== 'success') return '';
  const total = s.total ?? s.totalEntries;
  const shortened = s.skippedOrShortened ?? s.shortened;
  const method =
    s.retrieval === 'hybrid'
      ? '混合检索'
      : s.retrieval === 'semantic'
        ? '语义检索'
        : s.retrieval === 'keyword'
          ? '关键词检索'
          : undefined;
  return [
    s.bookTitle && !s.details?.length && '《' + s.bookTitle + '》',
    s.selectionIssue === 'agent_format'
      ? '子代理未能筛选，按搜索排名保留候选网页'
      : s.executor === 'agent' ? '子代理' : s.executor === 'main' && '主模型',
    !unavailable(s) && method,
    s.indexStatus === 'limited' && '正文索引覆盖不完整',
    s.name === 'load_reading_skill' && s.skill && (skillLabel(s.skill) ?? (s.skillName ? customSkillName(s.skillName) : '自定义技能')),
    s.name === 'discover_tools' && !!s.added?.length && s.added.map(toolName).join('、'),
    view,
    s.expression && s.result != null && s.expression + ' = ' + s.result,
    !unavailable(s) &&
      s.returned != null &&
      (s.offset != null && s.returned > 0
        ? '第 ' + (s.offset + 1) + '–' + (s.offset + s.returned) + ' 条'
        : '返回 ' + s.returned + ' 条'),
    total != null && '共 ' + total + ' 条',
    s.covered != null && '本轮已覆盖 ' + s.covered + ' 条',
    !!shortened && '省略或截短 ' + shortened + ' 条',
    (s.complete === false || s.hasMore) && '仅部分结果',
    s.thoughtsDenied && '未获准读取想法',
    !!s.unreadableSessions && '跳过 ' + s.unreadableSessions + ' 个无法读取的会话',
    chapterRange(s),
    s.characters != null && '读取 ' + s.characters + ' 字',
    s.truncated && '已截短',
    s.requiresConfirmation && '生成 ' + (s.count ?? 1) + ' 条待确认提议',
    !!s.unchangedCount && s.unchangedCount + ' 项已是目标状态',
    !unavailable(s) &&
      searchKinds.has(s.name) &&
      (s.returned ?? 0) > 0 &&
      !s.details?.length &&
      '没有可显示的摘要',
    !!s.details?.length && (s.returned ?? 0) > s.details.length && '展示 ' + s.details.length + ' 条摘要',
  ]
    .filter(Boolean)
    .join(' · ');
}

function publicLink(value: string) {
  try {
    if (!/^https?:\/\//i.test(value) || /[\s\\\x00-\x1f\x7f]/.test(value)) return;
    const url = new URL(value);
    if (
      url.username ||
      url.password ||
      url.port === '0' ||
      /\b(?:api[_-]?key|(?:access[_-]?|refresh[_-]?)?token|authorization|password|secret|signature|x-amz-signature|x-goog-signature|credential|session[_-]?id|auth|sig|key)\s*[:=]/i.test(
        decodeURIComponent(value),
      )
    )
      return;
    return url;
  } catch {
    return;
  }
}

const sourceLabels = {
  thought: '我的想法',
  reply: 'AI 回复',
  note: '普通笔记',
  bookmark: '书签',
  passage: '原文',
};

function ChatLink({ source }: { source: ChatToolSource }) {
  const location = useLocation();
  const { title, archived, sessionId, messageId, answerId, role, turn, version, revision,
    bookKey, start, end, textOffset } = source;
  const target = { sessionId, messageId, answerId, role, turn, version, revision, bookKey, start, end, textOffset };
  const label = [
    title || '未命名会话', archived && '已归档', turn && '第 ' + turn + ' 轮',
    (role === 'assistant' ? '回答' : '提问') + (version ? ' v' + version : ''),
    start != null && '命中位置 ' + (start + 1), !!textOffset && '续读位置 ' + (textOffset + 1),
    source.textComplete === false && '本次只读取了部分正文',
  ].filter(Boolean).join(' · ');
  if (!source.sessionId || !source.messageId) return <p>{label} · 无法定位原消息</p>;
  return <Link className="block min-h-9 py-2 text-[var(--anx-primary)] underline"
    to={'/ai?' + chatParams({ id: source.sessionId }, target)}
    state={{ chatReturn: location.key, chatHit: target }}>
    {label}
  </Link>;
}

function Source({ source, bookTitle }: { source: ToolSource; bookTitle?: string }) {
  if (source.kind === 'chat') return <ChatLink source={source} />;
  if (source.kind === 'web') {
    const link = publicLink(source.url);
    return link ? (
      <a
        href={link.href}
        target="_blank"
        rel="noopener noreferrer"
        onClick={nativeExternalLink}
        className="block py-1 text-[var(--anx-primary)] underline"
      >
        {source.title} · {link.host}
      </a>
    ) : null;
  }
  const title = source.bookTitle || bookTitle;
  const excerpt =
    source.kind === 'passage'
      ? source.excerpt
      : source.excerpt.replace(/^(?:读者想法|我的想法|AI 回复|读者笔记|书签)：/, '');
  return (
    <div className="mt-1.5 border-l-2 border-[var(--anx-outline-variant)] pl-2">
      <div className="text-[var(--anx-on-surface-variant)]">
        {[
          source.index && '[' + source.index + ']',
          sourceLabels[source.kind],
          title && '《' + title + '》',
          source.chapter,
        ]
          .filter(Boolean)
          .join(' · ')}
      </div>
      <p className="text-[13px]">{excerpt}</p>
    </div>
  );
}

function ToolGroup({ steps, live }: { steps: ToolReceipt[]; live?: boolean }) {
  const last = steps.at(-1)!;
  return (
    <details aria-label="工具过程" className="group/steps min-w-0 whitespace-normal text-xs leading-relaxed">
      <summary className="flex min-h-8 cursor-pointer list-none items-center gap-1 text-[var(--anx-primary)] [&::-webkit-details-marker]:hidden">
        <ChevronRight size={14} className="shrink-0 group-open/steps:rotate-90" aria-hidden />
        <span className="min-w-0 [overflow-wrap:anywhere]" aria-live={live ? 'polite' : undefined}>
          {live && last.status === 'pending' ? (
            <PendingCall key={steps.length + last.name} step={last} previous={steps.at(-2)} />
          ) : (
            progress(steps)
          )}
        </span>
      </summary>
      <ol className="mb-1.5 max-h-[min(42dvh,22rem)] list-decimal space-y-3 overflow-y-auto overscroll-contain border-b border-[var(--anx-outline-variant)] pt-1 pr-1 pb-2 pl-9">
        {steps.map((step, index) => {
          const summary = toolSummary(step);
          return (
            <li key={index} className="[overflow-wrap:anywhere]">
              <strong>
                {toolName(step.name)} · {resultStatus(step, live)}
              </strong>
              {summary && <div className="text-[var(--anx-on-surface-variant)]">{summary}</div>}
              {step.status === 'success' &&
                !unavailable(step) &&
                step.details?.map((row, i) => <Source key={i} source={row} bookTitle={step.bookTitle} />)}
              {step.requiresConfirmation && <p>提议是否已应用，请查看确认记录。</p>}
            </li>
          );
        })}
      </ol>
    </details>
  );
}

// Each SSE packet replaces the whole timeline. Key groups by their first entry
// so that later calls, text deltas and the saved record keep disclosures open.
export const ToolSteps = memo(function ToolSteps({ steps, live }: { steps?: ToolReceipt[]; live?: boolean }) {
  if (!steps?.length) return null;
  const rows: ReactNode[] = [];
  let calls: ToolReceipt[] = [];
  let start = 0;
  for (const [index, step] of steps.entries()) {
    if (step.name !== 'assistant_progress') {
      if (!calls.length) start = index;
      calls.push(step);
      continue;
    }
    if (step.status !== 'success' || typeof step.text !== 'string' || !step.text.trim()) continue;
    if (calls.length) {
      rows.push(<ToolGroup key={start} steps={calls} />);
      calls = [];
    }
    rows.push(
      <p
        key={index}
        data-assistant-progress=""
        className="my-1.5 min-w-0 text-sm leading-relaxed whitespace-pre-wrap text-[var(--anx-on-surface-variant)] [overflow-wrap:anywhere]"
      >
        {step.text}
      </p>,
    );
  }
  if (calls.length) rows.push(<ToolGroup key={start} steps={calls} live={live} />);
  return rows;
});

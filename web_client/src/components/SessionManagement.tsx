import { notify } from './Notifications';
import { useState } from 'react';
import { useQueryClient } from '@tanstack/react-query';
import { libraryStorageKey, requestJson } from '../api/client';
import type { AiChatMessage, AiSession, CloudBook } from '../api/types';

export function chatTags(session: AiSession) {
  // A deliberately empty custom list hides generated tags on every device.
  return (session.customTags ?? session.generatedTags ?? []).map((t) => t.trim()).filter(Boolean);
}

function tagChoices(session: AiSession) {
  const tags = chatTags(session);
  return tags.length
    ? tags.map((name) => ['tag:' + name.toLowerCase(), name] as const)
    : [['untagged', '未打标签'] as const];
}

export function taggedChats(sessions: AiSession[], value: string) {
  if (!value) return sessions;
  return sessions.filter((s) => tagChoices(s).some(([key]) => key === value));
}

export function SessionManagement({
  sessions,
  filter,
  onFilter,
  allowClear,
  busy,
  onRemoved,
}: {
  sessions: AiSession[];
  filter: string;
  onFilter: (tag: string) => void;
  allowClear: boolean;
  busy: boolean;
  onRemoved: (ids: string[]) => void;
}) {
  const [library] = useState(() => libraryStorageKey('chat-maintenance'));
  const client = useQueryClient();
  const [clearing, setClearing] = useState(false);
  const [status, setStatus] = useState('');
  const choices = new Map<string, { name: string; count: number }>();
  for (const s of sessions) {
    for (const [key, name] of new Map(tagChoices(s))) {
      const current = choices.get(key);
      if (current) current.count++;
      else choices.set(key, { name, count: 1 });
    }
  }
  const ordinary = sessions.filter(
    (s) => !s.pinned && !s.archived && !s.readOnly && !!s.revision && s.messages.at(-1)?.role !== 'user',
  );
  const clear = async () => {
    const targets = ordinary.map(({ id, revision }) => ({ id, revision }));
    if (
      !allowClear ||
      busy ||
      clearing ||
      !targets.length ||
      !window.confirm(
        `清理本库的 ${targets.length} 条普通对话及其所有分支？\n置顶、归档、只读和等待回复的对话会保留。其他已连接设备也会清理相同版本，无法撤销。`,
      )
    )
      return;
    if (library !== libraryStorageKey('chat-maintenance')) return;
    setClearing(true);
    setStatus('');
    try {
      const { count } = await requestJson<{ count: number }>('/api/ai/maintenance/clear', {
        method: 'POST',
        body: JSON.stringify({ confirmed: true, targets }),
      });
      if (library !== libraryStorageKey('chat-maintenance')) return;
      onRemoved(targets.map((t) => t.id));
      notify(`已清理 ${count} 条普通对话。`);
    } catch {
      setStatus('未确认清理结果，请刷新列表后重新核对。');
    } finally {
      if (library === libraryStorageKey('chat-maintenance')) {
        await client.invalidateQueries({ queryKey: ['aiSessions'] });
        setClearing(false);
      }
    }
  };
  return (
    <>
      <div className="flex items-center gap-2 text-xs">
        <select
          aria-label="按对话标签筛选"
          className="min-w-0 flex-1 rounded-xl border bg-[var(--anx-surface)] px-2 py-2"
          value={filter}
          onChange={(e) => {
            onFilter(e.target.value);
            setStatus('');
          }}
        >
          <option value="">全部标签（{sessions.length}）</option>
          {!choices.has('untagged') && <option value="untagged">未打标签（0）</option>}
          {filter.startsWith('tag:') && !choices.has(filter) && (
            <option value={filter}>#{filter.slice(4)}（0）</option>
          )}
          {[...choices].map(([key, { name, count }]) => (
            <option key={key} value={key}>
              {key === 'untagged' ? '' : '#'}
              {name}（{count}）
            </option>
          ))}
        </select>
        {allowClear && (
          <button
            type="button"
            className="shrink-0 rounded px-1 py-2 text-red-600 disabled:opacity-50"
            disabled={busy || clearing || !ordinary.length}
            onClick={() => void clear()}
          >
            {clearing ? '清理中…' : '清理普通对话'}
          </button>
        )}
      </div>
      {status && (
        <p role="status" className="text-xs">
          {status}
        </p>
      )}
    </>
  );
}

export function chatMarkdown(session: AiSession, path: AiChatMessage[], book?: Pick<CloudBook, 'title'> & {author?: string}) {
  const title = session.customTitle || session.title || 'AI 对话';
  const lines = [
    `# ${title}`,
    '',
    book
      ? `> 关联书籍：《${book.title}》${book.author ? ` — ${book.author}` : ''}`
      : session.bookKey
        ? '> 关联书籍暂不可用'
        : '> 全局 AI 对话',
  ];
  const tags = chatTags(session);
  if (tags.length) lines.push('> 标签：' + tags.join('、'));
  if (session.leaves?.length) lines.push('> 仅含当前分支');
  lines.push('');
  for (const m of path) {
    if (m.internal || m.role === 'system') continue;
    lines.push(m.role === 'user' ? '## 读者提问' : '## AI 回答', '');
    if (m.model) lines.push('> 模型：' + m.model, '');
    if (m.images?.length) lines.push(`*[附图 ${m.images.length} 张，未嵌入文件]*`, '');
    if (m.missingImage) lines.push('*[原图不可用]*', '');
    lines.push(m.content, '');
    if (m.interruption) lines.push('*[回答已中断]*', '');
    if (m.citations?.length) {
      lines.push('**引文来源：**');
      for (const c of m.citations)
        lines.push(`- [${c.index}] 《${c.bookTitle || c.bookKey}》· ${c.chapter}：${c.excerpt}`);
      lines.push('');
    }
  }
  return lines.join('\n');
}

import { useState } from 'react';
import { useQuery } from '@tanstack/react-query';
import { api } from '../api/client';
import type { CloudServicesConfig } from '../api/types';
import { SemanticTool } from './SemanticIndex';
import { AgentModelSelect } from './AgentModelSelect';

export interface OtherBook {
  bookKey: string;
  fileSha256: string;
  passages: boolean;
  annotations: boolean;
  semanticModel?: string;
}

export function OtherBookTools({
  current,
  selected,
  change,
  blocked,
  config,
  agent,
  changeAgent,
}: {
  current?: string;
  selected: OtherBook[];
  change: (books: OtherBook[]) => void;
  blocked: (id: string) => boolean;
  config?: CloudServicesConfig;
  agent?: string;
  changeAgent: (route?: string) => void;
}) {
  const [open, setOpen] = useState(false);
  const [query, setQuery] = useState('');
  const books = useQuery({ queryKey: ['books', 'lookup'], queryFn: () => api.listBooks(), enabled: open });
  const choices = (books.data?.books ?? []).filter((b) => !b.isDeleted && b.bookKey !== current);
  const checked = new Map(selected.map((b) => [b.bookKey, b]));
  const results = choices.filter(
    (b) =>
      !checked.has(b.bookKey) &&
      (b.title + ' ' + b.author).toLowerCase().includes(query.trim().toLowerCase()),
  );
  return (
    <details className="min-w-0" open={open} onToggle={(e) => setOpen(e.currentTarget.open)}>
      <summary className="cursor-pointer">
        本轮另选可检索的书{selected.length ? ' · ' + selected.length : ''}
      </summary>
      {open && (
        <>
          <p className="my-1 text-xs">
            仅本轮允许模型检索勾选的原文或普通标注、书签。书名、作者和命中内容会发送给对话模型，不含想法和
            AI 回复。
          </p>
          <input
            aria-label="搜索其他书籍"
            className="my-1 w-full rounded border p-1"
            placeholder="搜索书名或作者"
            value={query}
            onChange={(e) => setQuery(e.target.value)}
          />
          {books.isError && <p role="alert">无法读取书架，请稍后重试。</p>}
          {books.isLoading && <p role="status">正在读取书架…</p>}
          {books.isSuccess && !results.length && !selected.length && (
            <p role="status">{query.trim() ? '没有符合条件的其他书籍。' : '书架里暂无其他书籍。'}</p>
          )}
          {selected.map(
            (b) =>
              !choices.some((c) => c.bookKey === b.bookKey && c.fileSha256 === b.fileSha256) &&
              !books.isLoading && (
                <button
                  type="button"
                  className="block"
                  key={b.bookKey}
                  onClick={() => change(selected.filter((v) => v.bookKey !== b.bookKey))}
                >
                  移除已失效的选择 · {b.bookKey}
                </button>
              ),
          )}
          {[
            ...choices.filter((b) => checked.has(b.bookKey) && checked.get(b.bookKey)?.fileSha256 === b.fileSha256),
            ...results.slice(0, 20),
          ].map((book) => {
            const item = checked.get(book.bookKey);
            return (
              <fieldset
                key={book.bookKey}
                className="my-2 min-w-0 rounded-lg border p-2"
                disabled={!book.fileSha256 || (!item && selected.length >= 8)}
              >
                <legend className="max-w-full break-words">
                  {book.title} · {book.author} · {book.format}
                </legend>
                <small className="block">{book.fileSha256?.slice(0, 10) ?? '原件不可用'}</small>
                {(['passages', 'annotations'] as const).map((field) => (
                  <label key={field} className="mr-3">
                    <input
                      type="checkbox"
                      checked={!!item?.[field]}
                      disabled={blocked(field === 'passages' ? 'search_book' : 'search_notes')}
                      onChange={(e) => {
                        const next: OtherBook = {
                          ...(item ?? {
                            bookKey: book.bookKey,
                            fileSha256: book.fileSha256!,
                            passages: false,
                            annotations: false,
                          }),
                          [field]: e.target.checked,
                        };
                        if (!next.passages) delete next.semanticModel;
                        const others = selected.filter((b) => b.bookKey !== book.bookKey);
                        change(next.passages || next.annotations ? [...others, next] : others);
                      }}
                    />{' '}
                    {field === 'passages' ? '原文' : '标注和书签'}
                  </label>
                ))}
                {item?.passages && (
                  <SemanticTool
                    compact
                    bookKey={item.bookKey}
                    value={item.semanticModel}
                    change={(semanticModel) =>
                      change(selected.map((b) => b === item ? { ...b, semanticModel } : b))
                    }
                  />
                )}
              </fieldset>
            );
          })}
          {results.length > 20 && <small>只列出前 20 本，请输入书名或作者缩小范围。</small>}
          {selected.length >= 8 && <small>本轮最多另选 8 本。</small>}
          {selected.some((b) => b.passages) && (
            <AgentModelSelect
              task="bookAgent"
              additional
              config={config}
              value={agent}
              change={changeAgent}
            />
          )}
          {!!selected.length && (
            <button type="button" className="block rounded border px-2 py-1" onClick={() => change([])}>
              清空另选书籍
            </button>
          )}
        </>
      )}
    </details>
  );
}

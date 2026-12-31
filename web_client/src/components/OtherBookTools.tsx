import { useState } from 'react';
import { useQuery } from '@tanstack/react-query';
import { api } from '../api/client';
import { ShelfCover } from './BookCard';
import { ReferenceDialog } from '../reader/ReferenceDialog';

export interface OtherBook {
  bookKey: string;
  fileSha256: string;
  title: string;
  detail?: string;
}

export function OtherBookTools({
  current,
  selected,
  change,
  close,
  library,
}: {
  current?: string;
  selected: OtherBook[];
  change: (books: OtherBook[]) => void;
  close: () => void;
  library: boolean;
}) {
  const [query, setQuery] = useState('');
  const [chosen, setChosen] = useState(selected);
  const [limit, setLimit] = useState(50);
  const books = useQuery({ queryKey: ['books', 'lookup'], queryFn: () => api.listBooks() });
  const available = (books.data?.books ?? []).filter((b) => !b.isDeleted);
  const choices = available.filter((b) => b.bookKey !== current);
  const checked = new Map(chosen.map((b) => [b.bookKey, b]));
  const results = choices.filter((b) =>
    (b.title + ' ' + b.author).toLowerCase().includes(query.trim().toLowerCase()),
  );
  const stale = books.isSuccess
    ? chosen.filter(
        (b) =>
          !choices.some(
            (c) => c.bookKey === b.bookKey && c.hasFile !== false && c.fileSha256 === b.fileSha256,
          ),
      )
    : [];
  const labels = new Map<string, number>();
  const titles = new Map<string, number>();
  const label = (book: (typeof choices)[number]) =>
    [book.title, book.author, book.format?.toUpperCase()].filter(Boolean).join(' · ');
  for (const book of available) {
    labels.set(label(book), (labels.get(label(book)) ?? 0) + 1);
    titles.set(book.title, (titles.get(book.title) ?? 0) + 1);
  }
  return (
    <ReferenceDialog title="选书" onClose={close} guardReaderTouch>
      <p className="mb-2">
        {current && '本书已在范围内。'}另选的书只用于这一问，按「书内搜索」和「搜索笔记」的开关查找。
        {library && '选书后将退出全库范围。'}
      </p>
      <input
        aria-label="搜索书名或作者"
        className="anx-field"
        placeholder="搜索书名或作者"
        value={query}
        onChange={(e) => {
          setQuery(e.target.value);
          setLimit(50);
        }}
      />
      <div className="my-2 min-h-0 overflow-auto overscroll-contain">
        {books.isError && <p role="alert">无法读取书架，请稍后重试。</p>}
        {books.isLoading && <p role="status">正在读取书架…</p>}
        {books.isSuccess && !results.length && (
          <p role="status">{query.trim() ? '没有符合条件的书籍。' : '暂无可选书籍。'}</p>
        )}
        {stale.map((book) => (
          <button
            type="button"
            className="block py-2"
            key={book.bookKey}
            onClick={() => setChosen(chosen.filter((b) => b !== book))}
          >
            移除已失效的选择 · 《{book.title}》
          </button>
        ))}
        {results.slice(0, limit).map((book) => {
          const item = checked.get(book.bookKey);
          const duplicate = labels.get(label(book))! > 1;
          const details = [book.author, book.format?.toUpperCase(), duplicate && book.fileSha256?.slice(0, 8)]
            .filter(Boolean)
            .join(' · ');
          return (
            <label
              key={book.bookKey}
              className="flex cursor-pointer items-center gap-3 border-b border-[var(--anx-outline-variant)] py-2"
            >
              <span aria-hidden="true" className="h-11 w-8 shrink-0 overflow-hidden rounded-sm">
                <ShelfCover book={book} small />
              </span>
              <span className="min-w-0 flex-1 [overflow-wrap:anywhere]">
                <span className="block font-medium">{book.title}</span>
                <small className="opacity-75">
                  {details}
                  {(!book.fileSha256 || book.hasFile === false) && ' · 原件不可用'}
                </small>
              </span>
              <input
                type="checkbox"
                className="size-4 shrink-0 accent-[var(--anx-primary)]"
                checked={!!item && item.fileSha256 === book.fileSha256}
                disabled={!book.fileSha256 || book.hasFile === false || (!item && chosen.length >= 8)}
                onChange={(e) => {
                  const rest = chosen.filter((b) => b.bookKey !== book.bookKey);
                  setChosen(
                    e.target.checked
                      ? [
                          ...rest,
                          {
                            bookKey: book.bookKey,
                            title: book.title,
                            fileSha256: book.fileSha256!,
                            detail: titles.get(book.title)! > 1 ? details : undefined,
                          },
                        ]
                      : rest,
                  );
                }}
              />
            </label>
          );
        })}
        {results.length > limit && (
          <button
            type="button"
            className="w-full py-3 text-[var(--anx-primary)]"
            onClick={() => setLimit(limit + 50)}
          >
            显示更多 · 还有 {results.length - limit} 本
          </button>
        )}
      </div>
      <div className="flex flex-wrap items-center justify-between gap-2">
        <button type="button" disabled={!chosen.length} onClick={() => setChosen([])}>
          清空选择
        </button>
        {chosen.length >= 8 && <small>本轮最多另选 8 本。</small>}
        <button
          type="button"
          className="rounded-xl bg-[var(--anx-primary)] px-4 py-2 text-[var(--anx-on-primary)] disabled:opacity-50"
          disabled={!!stale.length || (!!chosen.length && !books.isSuccess)}
          onClick={() => {
            change(chosen);
            close();
          }}
        >
          确认 · {chosen.length}
        </button>
      </div>
    </ReferenceDialog>
  );
}

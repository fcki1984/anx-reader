import { useEffect, useState } from 'react';
import { useMutation, useQuery } from '@tanstack/react-query';
import { api, libraryStorageKey, requestJson } from '../api/client';
import { speechLimit, speechLimitChanged, speechLimitKey, speechLimits } from '../reader/speechMemory';

type Size = { bytes: number; count: number };
type BookSize = Size & { bookKey: string; title: string; author: string; format: string };
type Report = {
  files: Record<string, Size>;
  databaseBytes: number;
  images: Size;
  translations: Size & { limit: number; books: BookSize[] };
};
const categories: Record<string, string> = {
  book: '书籍',
  source: '转换前的原件',
  cover: '封面',
  font: '字体',
  bgimg: '阅读背景',
  vector: '向量索引',
  other: '其他文件',
};
const limits = [0, 1000, 5000, 10000, 20000, 50000];
function size(n: number) {
  const scale = n < 1024 ? 0 : n < 1024 ** 2 ? 1 : n < 1024 ** 3 ? 2 : 3;
  return (n / 1024 ** scale).toFixed(scale ? 1 : 0) + '\u00a0' + ['B', 'KiB', 'MiB', 'GiB'][scale];
}
const button = 'shrink-0 rounded-full border px-3 py-1.5 text-xs disabled:opacity-40';
const row = 'flex flex-wrap items-center justify-between gap-2';
const select = 'rounded-lg border bg-[var(--anx-surface)] p-2 text-sm';

export function CloudStoragePanel() {
  const [open, setOpen] = useState(false);
  const [audio, setAudio] = useState(speechLimit);
  const [audioError, setAudioError] = useState(false);
  const [search, setSearch] = useState('');
  const [display, setDisplay] = useState(20);
  const [notice, setNotice] = useState('');
  const usage = useQuery({
    queryKey: ['cloudStorage', libraryStorageKey('usage')],
    queryFn: ({ signal }) => requestJson<Report>('/api/storage', { signal }),
    enabled: open,
    staleTime: 0,
    refetchOnWindowFocus: false,
    retry: false,
  });
  const edit = useMutation({
    mutationFn: async (change: BookSize | { limit: number; previous: number }) => {
      if ('bookKey' in change) await api.clearTranslateCache(change.bookKey);
      else await requestJson('/api/translate/cache', { method: 'PATCH', body: JSON.stringify(change) });
    },
    onSuccess: async (_, change) => {
      await usage.refetch();
      setNotice('bookKey' in change ? '本书的云库译文缓存已清除。' : '云库译文缓存上限已更新。');
    },
    onError: async () => {
      await usage.refetch();
      setNotice('操作未确认，请核对最新用量后重试。');
    },
  });
  useEffect(() => {
    const update = (e: StorageEvent) => {
      if (!e.key || e.key === speechLimitKey()) setAudio(speechLimit());
    };
    window.addEventListener('storage', update);
    return () => window.removeEventListener('storage', update);
  }, []);
  const report = usage.data;
  const cache = report?.translations;
  const total = report && Object.values(report.files).reduce((sum, f) => sum + f.bytes, report.databaseBytes);
  const filter = search.trim().toLowerCase();
  const books = cache?.books.filter((b) => (b.title + ' ' + b.author).toLowerCase().includes(filter)) ?? [];
  const other = cache && cache.count - cache.books.reduce((n, b) => n + b.count, 0);
  const busy = usage.isFetching || edit.isPending || usage.isError;
  return (
    <details
      className="mb-4 min-w-0 rounded-2xl border p-4 text-sm"
      onToggle={(e) => setOpen(e.currentTarget.open)}
    >
      <summary className="cursor-pointer font-semibold">云库空间与阅读缓存</summary>
      <div className="mt-4 space-y-4">
        <div className={row}>
          <strong>云库已登记用量{report && ' · ' + size(total!)}</strong>
          <button
            className={button}
            disabled={usage.isFetching || edit.isPending}
            onClick={() => {
              setNotice('');
              void usage.refetch();
            }}
          >
            刷新用量
          </button>
        </div>
        {usage.isError && <p role="alert">无法刷新空间用量，请联网后重试。</p>}
        {usage.isLoading && <p>正在统计…</p>}
        {report && cache && (
          <>
            <dl className="space-y-1">
              {Object.entries(categories).map(([id, label]) => {
                const file = report.files[id];
                if (!file && !['book', 'cover', 'font', 'bgimg'].includes(id)) return null;
                return (
                  <div key={id} className={row}>
                    <dt>
                      {label} · {file?.count ?? 0} 个
                    </dt>
                    <dd>{size(file?.bytes ?? 0)}</dd>
                  </div>
                );
              })}
              <div className={row}>
                <dt>数据库及事务日志</dt>
                <dd>{size(report.databaseBytes)}</dd>
              </div>
              <div className={row + ' pl-3 text-xs opacity-75'}>
                <dt>其中对话附图 · {report.images.count} 张</dt>
                <dd>{size(report.images.bytes)}</dd>
              </div>
              <div className={row + ' pl-3 text-xs opacity-75'}>
                <dt>其中译文缓存 · {cache.count} 条</dt>
                <dd>{size(cache.bytes)}</dd>
              </div>
            </dl>
            <p className="text-xs opacity-75">
              按登记文件去重，含回收站保留文件。附图按编码文本计算，译文缓存含原文，均已计入数据库。清理后空间可复用，文件大小可能不变。
            </p>
            <section className="space-y-3 border-t pt-3">
              <label className={row}>
                <strong>全库译文缓存上限</strong>
                <select
                  aria-label="全库译文缓存上限"
                  className={select}
                  value={cache.limit}
                  disabled={busy}
                  onChange={(e) => {
                    const limit = Number(e.target.value);
                    if (
                      limit < cache.limit &&
                      !confirm(
                        (limit === 0
                          ? '停止缓存并清除全库已有译文？'
                          : '将全库译文缓存降至 ' + limit + ' 条？超出部分按最近使用时间淘汰。') +
                          '\n再次翻译可能产生费用。书籍、笔记和译名表会保留。',
                      )
                    )
                      return;
                    setNotice('');
                    edit.mutate({ limit, previous: cache.limit });
                  }}
                >
                  {[...new Set([...limits, cache.limit])].map((n) => (
                    <option key={n} value={n}>
                      {n ? n + ' 条' : '停止缓存'}
                    </option>
                  ))}
                </select>
              </label>
              <p className="text-xs opacity-75">
                {cache.limit ? '达到上限后，优先保留最近使用的译文。' : '停用后仍可主动翻译。'}
                所有连接本库的设备共用此上限。重新翻译可能产生费用。
              </p>
              {notice && <p role="status">{notice}</p>}
              {cache.books.length > 0 && (
                <input
                  className="anx-field"
                  value={search}
                  onChange={(e) => {
                    setSearch(e.target.value);
                    setDisplay(20);
                  }}
                  aria-label="筛选有译文缓存的书"
                  placeholder="按书名或作者查找译文缓存"
                />
              )}
              {books.slice(0, display).map((book) => (
                <div key={book.bookKey} className="flex items-center justify-between gap-2">
                  <div className="min-w-0 break-words">
                    <p>{book.title}</p>
                    <small className="opacity-75">
                      {[book.author, book.format.toUpperCase(), book.count + ' 条', size(book.bytes)]
                        .filter(Boolean)
                        .join(' · ')}
                    </small>
                  </div>
                  <button
                    className={button}
                    aria-label={'清除《' + book.title + '》的译文缓存'}
                    disabled={busy}
                    onClick={() => {
                      if (
                        !confirm(
                          '清除《' +
                            book.title +
                            '》在云库中的全部译文缓存？\n书籍、笔记和译名表会保留，再次翻译可能产生费用。',
                        )
                      )
                        return;
                      setNotice('');
                      edit.mutate(book);
                    }}
                  >
                    清除译文
                  </button>
                </div>
              ))}
              {books.length > display && (
                <button className={button} onClick={() => setDisplay(display + 20)}>
                  显示更多
                </button>
              )}
              {!books.length && (
                <p className="opacity-70">
                  {cache.books.length ? '未找到匹配的书。' : '当前书架没有已缓存的译文。'}
                </p>
              )}
              {!!other && (
                <p className="text-xs opacity-75">另有 {other} 条未关联当前书架的译文，计入全库上限。</p>
              )}
            </section>
          </>
        )}
        <section className="space-y-2 border-t pt-3">
          <label className={row}>
            <strong>浏览器音频缓存上限</strong>
            <select
              className={select}
              aria-label="浏览器音频缓存上限"
              value={audio}
              onChange={(e) => {
                const next = Number(e.target.value);
                if (
                  next < audio &&
                  !confirm(
                    (next === 0
                      ? '停止缓存并清除本库正在朗读的音频缓存？'
                      : '把音频上限降至 ' + next + ' MiB 并清除超出部分？') +
                      '\n仅影响本浏览器，再次合成可能产生费用。',
                  )
                )
                  return;
                try {
                  localStorage.setItem(speechLimitKey(), e.target.value);
                  window.dispatchEvent(new Event(speechLimitChanged));
                  setAudio(next);
                  setAudioError(false);
                } catch {
                  setAudioError(true);
                }
              }}
            >
              {speechLimits.map((n) => (
                <option key={n} value={n}>
                  {n ? n + ' MiB' : '停止缓存'}
                </option>
              ))}
            </select>
          </label>
          {audioError && <p role="alert">浏览器无法保存音频上限。</p>}
          <p className="text-xs opacity-75">
            在线朗读最多暂存 64
            段。音频只留在当前朗读面板的内存中，可在面板清除，关闭面板后自动释放。上限仅在本浏览器的当前云库生效。
          </p>
        </section>
      </div>
    </details>
  );
}

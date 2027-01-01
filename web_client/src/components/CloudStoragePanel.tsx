import { cloudState, saveIssues } from '../api/cloudState';
import { onReaderStateChange } from '../reader/readerState';
import { useEffect, useState } from 'react';
import { useMutation, useQuery } from '@tanstack/react-query';
import { api, libraryStorageKey, requestJson } from '../api/client';
import { parseCacheLimit, speechLimit, speechLimitChanged, speechLimitKey, speechLimits } from '../reader/speechMemory';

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

function CacheLimit({ label, unit, value, presets, disabled, change }: {
  label: string;
  unit: string;
  value: number;
  presets: number[];
  disabled: boolean;
  change: (next: number) => void;
}) {
  const [draft, setDraft] = useState<string>();
  const custom = draft !== undefined;
  const next = custom ? parseCacheLimit(draft) : undefined;
  const apply = (n: number) => {
    setDraft(undefined);
    if (!disabled && n !== value) change(n);
  };
  return (
    <div className={row}>
      <strong>{label}</strong>
      <select
        className={select + ' min-w-0 max-w-full'}
        aria-label={label}
        value={custom ? 'custom' : value}
        disabled={disabled}
        onChange={(e) => {
          if (e.target.value === 'custom') setDraft(String(value));
          else apply(Number(e.target.value));
        }}
      >
        {[...new Set([...presets, value])].map((n) => (
          <option key={n} value={n}>{n ? n + ' ' + unit : '停止缓存'}</option>
        ))}
        <option value="custom">自定义…</option>
      </select>
      {custom && (
        <div className="w-full space-y-1">
          <div className="flex flex-wrap items-center gap-2">
            <input
              aria-label={'自定义' + label}
              className={select + ' min-w-0 flex-1'}
              inputMode="numeric"
              autoFocus
              disabled={disabled}
              value={draft}
              onChange={(e) => setDraft(e.target.value)}
              onKeyDown={(e) => {
                if (e.nativeEvent.isComposing) return;
                if (e.key === 'Enter' && next !== undefined) apply(next);
                if (e.key === 'Escape') {
                  e.stopPropagation();
                  setDraft(undefined);
                }
              }}
            />
            <span>{unit}</span>
            <button type="button" className={button} disabled={disabled || next === undefined}
              onClick={() => next !== undefined && apply(next)}>应用</button>
            <button type="button" className={button} onClick={() => setDraft(undefined)}>取消</button>
          </div>
          <p className="text-xs opacity-75">
            {next === undefined ? '请输入能精确保存的非负整数。' : '输入 0 并确认后停止缓存。'}
          </p>
        </div>
      )}
    </div>
  );
}

export function CloudStoragePanel() {
  const [open, setOpen] = useState(false);
  const [audio, setAudio] = useState(speechLimit);
  const [savingAudio, setSavingAudio] = useState(false);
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
  useEffect(() => onReaderStateChange((keys) => {
    if (keys.includes(speechLimitKey())) setAudio(speechLimit());
  }), []);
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
              <CacheLimit
                key={cache.limit}
                label="全库译文缓存上限"
                unit="条"
                presets={limits}
                value={cache.limit}
                disabled={busy}
                change={(limit) => {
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
              />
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
          <CacheLimit
            key={audio}
            label="浏览器音频缓存上限"
            unit="MiB"
            presets={speechLimits}
            value={audio}
            disabled={savingAudio}
            change={async (next) => {
              if (next < audio && !confirm(
                (next === 0
                  ? '停止缓存并清除本库正在朗读的音频缓存？'
                  : '把音频上限降至 ' + next + ' MiB 并清除超出部分？') +
                '\n新上限适用于此云库的所有浏览器，再次合成可能产生费用。',
              )) return;
              setSavingAudio(true);
              try {
                cloudState.setItem(speechLimitKey(), String(next));
                await cloudState.flush(true);
                if (saveIssues().some((issue) => issue.key === 'speech.cacheMiB')) throw Error();
                window.dispatchEvent(new Event(speechLimitChanged));
                setAudio(speechLimit());
                setAudioError(false);
              } catch {
                setAudioError(true);
              } finally {
                setSavingAudio(false);
              }
            }}
          />
          {audioError && <p role="alert">未能将音频缓存上限保存到云库。</p>}
          <p className="text-xs opacity-75">
            在线朗读按上限暂存音频，优先保留最近播放的内容。音频只留在朗读面板的内存中，可手动清除，关闭面板后自动释放。缓存上限随云库保存。
          </p>
        </section>
      </div>
    </details>
  );
}

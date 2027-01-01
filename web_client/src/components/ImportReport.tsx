import { skipToken, useInfiniteQuery, useQuery, useQueryClient, type QueryClient } from '@tanstack/react-query';
import { ApiError, currentDeviceId, libraryStorageKey, requestJson } from '../api/client';
import { notify } from './Notifications';
import { pill, ShelfDialog, shelfError } from './ShelfDialogs';

type Report = { summary: string; details: string[] };
type Source = 'shelf' | 'scan';
type CloudResult = {
  fileName: string;
  outcome: 'imported' | 'duplicate' | 'deleted' | 'repaired' | 'edition' | 'failed';
  finishedAtMs: number;
  errorCode?: string;
  bookKey?: string;
  title?: string;
  isDeleted?: boolean;
  hasFile?: boolean;
  hasTextSource?: boolean;
};
const key = (source: Source | 'open') => ['importReport', libraryStorageKey(source), currentDeviceId()];

// Keep only the last text report per entry point in this tab. The queue
// can finish on a different route, without a mounted shelf or an open dialog.
export function finishImportReport(client: QueryClient, source: Source, report: Report) {
  const dialog = key('open');
  client.setQueryData(key(source), report);
  if (!window.location.pathname.startsWith('/read/')) {
    notify(report.summary, {
      label: '查看结果',
      onClick: () => {
        if (dialog[1] === libraryStorageKey('open') && dialog[2] === currentDeviceId())
          client.setQueryData(dialog, report);
      },
      duration: source === 'shelf' ? 6000 : undefined,
    });
  }
}

export function useImportReport(source: Source) {
  const client = useQueryClient();
  const { data: last } = useQuery<Report>({ queryKey: key(source), queryFn: skipToken, gcTime: Infinity });
  const open = (report: Report | { source: Source }) => client.setQueryData(key('open'), report);
  const cloudResults = (
    <button className={pill} onClick={() => open({ source })}>
      云端导入结果
    </button>
  );
  return {
    showLast() {
      const current = client.getQueryData<Report>(key(source));
      if (current) open(current);
    },
    finish(summary: string, details: string[]) {
      finishImportReport(client, source, { summary, details });
    },
    cloudResults,
    results: (
      <>
        {last && (
          <button className={pill} onClick={() => open(last)}>
            上次导入结果
          </button>
        )}
        {cloudResults}
      </>
    ),
  };
}

// The shell stays mounted when switching between settings and the shelf.
// Leaving for a reader discards the open dialog, never the saved reports.
export function ImportReportDialog() {
  const client = useQueryClient();
  const queryKey = key('open');
  const { data: report } = useQuery<Report | { source: Source } | null>({
    queryKey,
    queryFn: skipToken,
    gcTime: 0,
  });
  if (!report) return null;
  if ('source' in report)
    return (
      <ShelfDialog title="云端导入结果" close={() => client.setQueryData(queryKey, null)}>
        <CloudImportResults source={report.source} />
      </ShelfDialog>
    );
  return (
    <ShelfDialog title="导入结果" close={() => client.setQueryData(queryKey, null)}>
      <p>{report.summary}</p>
      <ul className="mt-2 space-y-2 text-xs [overflow-wrap:anywhere]">
        {report.details.map((line, i) => (
          <li key={i}>{line}</li>
        ))}
      </ul>
    </ShelfDialog>
  );
}

function CloudImportResults({ source }: { source: Source }) {
  const device = currentDeviceId();
  const results = useInfiniteQuery({
    queryKey: ['cloudImportResults', libraryStorageKey(source), device],
    initialPageParam: '',
    queryFn: ({ signal, pageParam }) =>
      requestJson<{ nextCursor?: string; results: CloudResult[] }>(
        '/api/import/results?source=' + source + (pageParam ? '&before=' + encodeURIComponent(pageParam) : ''),
        { headers: device ? { 'X-Anx-Device': device } : undefined, signal },
      ),
    getNextPageParam: page => page.nextCursor,
    retry: false,
    gcTime: 0,
    networkMode: 'always',
  });
  const items = results.data?.pages.flatMap(page => page.results) ?? [];
  const labels = {
    imported: '已导入',
    repaired: '已补齐原件',
    duplicate: '跳过重复原件',
    deleted: '导入时在回收站',
    edition: '已另存新版',
    failed: '未导入',
  };
  return (
    <>
      <div className="mb-2 flex flex-wrap items-center gap-2">
        <p>{source === 'shelf' ? '书架上传' : '扫描文件夹'} · 仅显示云端已处理的结果</p>
        <button className={pill} disabled={results.isFetching} onClick={() => void results.refetch()}>
          刷新
        </button>
      </div>
      {results.isFetching && <p role="status">正在核对云端结果…</p>}
      {results.isError && <p role="alert">未能核对导入结果。{shelfError(results.error)}</p>}
      {results.data && (
        <>
          <p className="text-xs opacity-70">
            {items.length ? '已显示 ' + items.length + ' 项' : '暂无云端导入结果'}
          </p>
          <ol className="mt-2 space-y-2 text-xs [overflow-wrap:anywhere]">
            {items.map((item, index) => (
              <li key={index} className="border-t border-[var(--anx-outline-variant)] py-2">
                {item.fileName} · {labels[item.outcome]} · {new Date(item.finishedAtMs).toLocaleString()}
                {item.errorCode && <span className="block">
                  {shelfError(new ApiError(400, item.errorCode, ''))}
                </span>}
                {item.bookKey && (
                  <span className="block opacity-80">
                    {item.title === undefined
                      ? '当前书库未找到这本书'
                      : '《' +
                        item.title +
                        '》 · ' +
                        (item.isDeleted ? '当前在回收站' : '当前在书架') +
                        (item.hasTextSource === undefined
                          ? item.hasFile ? ' · 有原件' : ' · 缺原件'
                          : (item.hasFile ? ' · 有阅读文件' : ' · 缺阅读文件') +
                            (item.hasTextSource ? ' · 有 TXT 原件' : ' · 缺 TXT 原件'))}
                  </span>
                )}
              </li>
            ))}
          </ol>
          {results.hasNextPage && (
            <button type="button" className={pill} disabled={results.isFetching}
              onClick={() => void results.fetchNextPage()}>
              {results.isFetchNextPageError ? '重试加载更早的结果' : '加载更早的结果'}
            </button>
          )}
        </>
      )}
    </>
  );
}

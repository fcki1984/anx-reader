import { skipToken, useQuery, useQueryClient, type QueryClient } from '@tanstack/react-query';
import { currentDeviceId, libraryStorageKey } from '../api/client';
import { notify } from './Notifications';
import { pill, ShelfDialog } from './ShelfDialogs';

type Report = { summary: string; details: string[] };
type Source = 'shelf' | 'scan';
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
  const open = (report: Report) => client.setQueryData(key('open'), report);
  return {
    showLast() {
      const current = client.getQueryData<Report>(key(source));
      if (current) open(current);
    },
    finish(summary: string, details: string[]) {
      finishImportReport(client, source, { summary, details });
    },
    results: last && (
      <button className={pill} onClick={() => open(last)}>
        上次导入结果
      </button>
    ),
  };
}

// The shell stays mounted when switching between settings and the shelf.
// Leaving for a reader discards the open dialog, never the saved reports.
export function ImportReportDialog() {
  const client = useQueryClient();
  const queryKey = key('open');
  const { data: report } = useQuery<Report | null>({ queryKey, queryFn: skipToken, gcTime: 0 });
  if (!report) return null;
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

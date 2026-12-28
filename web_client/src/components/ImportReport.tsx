import { skipToken, useQuery, useQueryClient } from '@tanstack/react-query';
import { libraryStorageKey } from '../api/client';
import { notify } from './Notifications';
import { pill, ShelfDialog } from './ShelfDialogs';

type Report = { summary: string; details: string[] };
type Source = 'shelf' | 'scan';
const key = (source: Source | 'open') => ['importReport', libraryStorageKey(source)];

// Keep only the last text report per entry point in this tab. The upload
// itself can outlive its page, but the selected File objects stay page-local.
export function useImportReport(source: Source) {
  const client = useQueryClient();
  const { data: last } = useQuery<Report>({ queryKey: key(source), queryFn: skipToken, gcTime: Infinity });
  const open = (report: Report) => client.setQueryData(key('open'), report);
  return {
    finish(summary: string, details: string[]) {
      const report = { summary, details };
      client.setQueryData(key(source), report);
      if (!window.location.pathname.startsWith('/read/')) {
        notify(summary, {
          label: '查看结果',
          onClick: () => open(report),
          duration: source === 'shelf' ? 6000 : undefined,
        });
      }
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

import { currentDeviceId, requestJson } from './client';

export type Backup = {
  fileName: string;
  sizeBytes: number;
  createdAtMs: number;
  type: 'legacy' | 'manual' | 'scheduled';
};
export type BackupPlan = {
  enabled: boolean;
  time: string;
  utcOffsetMinutes: number;
  maxCount: number;
  revision: number;
};
export type BackupSchedule = BackupPlan & {
  nextRunMs?: number;
  dueAtMs?: number;
  last?: { state: 'running' | 'success' | 'failed' | 'interrupted' | 'busy'; atMs: number };
};
export type BackupList = { backups: Backup[]; schedule: BackupSchedule };

export type LogEntry = {
  id: number;
  atMs: number;
  category: string;
  status: 'ok' | 'error' | 'cancelled';
  durationMs: number;
  httpStatus?: number;
  code?: string;
  message?: string;
};
export type LogReport = {
  enabled: boolean;
  limit: number;
  total?: number;
  sizeBytes?: number;
  nextBefore?: string;
  entries: LogEntry[];
};

function admin<T>(path: string, init: RequestInit) {
  const device = currentDeviceId();
  return requestJson<T>('/api/admin/' + path, {
    ...init,
    headers: device ? { 'X-Anx-Device': device } : undefined,
  });
}

export const maintenance = {
  list: (signal: AbortSignal) => admin<BackupList>('backups', { signal }),
  schedule: (plan: BackupPlan) =>
    admin<BackupSchedule>('backups/schedule', { method: 'PUT', body: JSON.stringify(plan) }),
  remove: (fileName: string) =>
    admin<{ ok: boolean }>('backups/' + encodeURIComponent(fileName), { method: 'DELETE' }),
  logs: (signal: AbortSignal, before?: string) =>
    admin<LogReport>('logs' + (before ? '?before=' + encodeURIComponent(before) : ''), { signal }),
  setLogging: (enabled: boolean) =>
    admin<LogReport>('logs', { method: 'PATCH', body: JSON.stringify({ enabled }) }),
  clearLogs: () => admin<LogReport>('logs', { method: 'DELETE', body: JSON.stringify({ confirm: true }) }),
};

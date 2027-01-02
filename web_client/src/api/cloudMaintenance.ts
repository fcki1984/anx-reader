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

export const logLevels = ['DEBUG', 'INFO', 'WARNING', 'ERROR', 'OFF'] as const;
export type LogLevel = (typeof logLevels)[number];
export type LogSettings = { level: LogLevel } | { capacityMb: number };
export type LogEntry = {
  level: Exclude<LogLevel, 'OFF'>;
  operation?: string;
  trace?: string;
  related?: boolean;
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
  level: LogLevel;
  total: number;
  sizeBytes: number;
  capacityMb: number;
  segments: number;
  activeBytes: number;
  revision?: string;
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
  logs: async (signal: AbortSignal, before?: string, trace?: string, previous?: LogReport) => {
    const query = new URLSearchParams();
    if (before) query.set('before', before);
    if (trace) query.set('trace', trace);
    if (!before && !trace && previous?.revision) {
      query.set('since', [previous.revision, previous.level, previous.capacityMb].join('.'));
    }
    const result = await admin<LogReport | { unchanged: true }>('logs' + (query.size ? '?' + query : ''), {
      signal,
    });
    if (!('unchanged' in result)) return result;
    if (!previous) throw new Error('Missing previous log page');
    return previous;
  },
  setLogging: (settings: LogSettings) =>
    admin<LogReport>('logs', { method: 'PATCH', body: JSON.stringify(settings) }),
  clearLogs: () => admin<LogReport>('logs', { method: 'DELETE', body: JSON.stringify({ confirm: true }) }),
};

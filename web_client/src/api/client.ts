import type {
  AiCitation,
  AiSession,
  AuthMe,
  CloudAssetItem,
  CloudBook,
  CloudDevice,
  CloudGroup,
  CloudNote,
  CloudServicesConfig,
  CloudTag,
  CloudTheme,
  ComicManifest,
  ReadingDataItem,
  ReadingStatistics,
  SearchHit,
  SearchIndexStatus,
} from './types';

export class ApiError extends Error {
  constructor(
    public readonly status: number,
    public readonly code: string,
    message: string,
  ) {
    super(message);
  }
}

async function requestJson<T>(
  url: string,
  init: RequestInit = {},
): Promise<T> {
  const method = (init.method ?? 'GET').toUpperCase();
  const headers = new Headers(init.headers);
  if (method !== 'GET' && method !== 'HEAD') {
    headers.set('X-Anx-Client', 'web');
    if (init.body && typeof init.body === 'string' && !headers.has('Content-Type')) {
      headers.set('Content-Type', 'application/json');
    }
  }
  const res = await fetch(url, {
    ...init,
    method,
    headers,
    credentials: 'include',
  });
  if (!res.ok) {
    let code = 'request_failed';
    let message = `HTTP ${res.status}`;
    try {
      const data = (await res.json()) as { error?: string; message?: string };
      if (data.error) code = data.error;
      if (data.message) message = data.message;
    } catch {
      // ignore non-json error bodies
    }
    throw new ApiError(res.status, code, message);
  }
  return (await res.json()) as T;
}

export function bookFileUrl(book: CloudBook): string {
  const rawBase = book.filePath.split('/').pop() || `book.${book.format || 'epub'}`;
  const safeBase = rawBase.includes('.') ? rawBase : `${rawBase}.${book.format || 'epub'}`;
  return `/api/books/${encodeURIComponent(book.bookKey)}/file/${encodeURIComponent(safeBase)}`;
}

export function bookCoverUrl(book: CloudBook): string {
  return `/api/books/${encodeURIComponent(book.bookKey)}/cover?v=${encodeURIComponent(book.coverSha256 ?? '')}`;
}

export function comicPageUrl(bookKey: string, index: number): string {
  return `/api/comics/${encodeURIComponent(bookKey)}/page/${index}`;
}

export const api = {
  health: () =>
    requestJson<{ status: string; version: string; configured: boolean; libraryId: string }>(
      '/api/health',
    ),

  me: () => requestJson<AuthMe>('/api/auth/me'),

  login: (password: string) =>
    requestJson<{ mode: string; deviceId: string; libraryId: string }>('/api/auth/login', {
      method: 'POST',
      body: JSON.stringify({ password, mode: 'web' }),
    }),

  logout: () => requestJson<{ ok: boolean }>('/api/auth/logout', { method: 'POST' }),

  listDevices: () =>
    requestJson<{ currentDeviceId: string; devices: CloudDevice[] }>('/api/devices'),

  renameDevice: (deviceId: string, deviceName: string) =>
    requestJson<{ ok: boolean }>(`/api/devices/${encodeURIComponent(deviceId)}`, {
      method: 'PATCH',
      body: JSON.stringify({ deviceName }),
    }),

  revokeDevice: (deviceId: string) =>
    requestJson<{ ok: boolean }>(`/api/devices/${encodeURIComponent(deviceId)}`, {
      method: 'DELETE',
    }),

  listBooks: (params?: {
    deleted?: boolean;
    groupKey?: string;
    tagKey?: string;
    format?: string;
    q?: string;
    sort?: string;
  }) => {
    const sp = new URLSearchParams();
    if (params?.deleted) sp.set('deleted', '1');
    if (params?.groupKey) sp.set('groupKey', params.groupKey);
    if (params?.tagKey) sp.set('tagKey', params.tagKey);
    if (params?.format) sp.set('format', params.format);
    if (params?.q) sp.set('q', params.q);
    if (params?.sort) sp.set('sort', params.sort);
    const qs = sp.toString();
    return requestJson<{ latestSeq: number; books: CloudBook[] }>(
      `/api/books${qs ? `?${qs}` : ''}`,
    );
  },

  getBook: (bookKey: string) =>
    requestJson<CloudBook>(`/api/books/${encodeURIComponent(bookKey)}`),

  importBookFile: async (file: File, groupKey?: string): Promise<CloudBook> => {
    const sp = groupKey ? `?groupKey=${encodeURIComponent(groupKey)}` : '';
    const buf = await file.arrayBuffer();
    return requestJson<CloudBook>(`/api/books/import${sp}`, {
      method: 'POST',
      headers: {
        'X-Filename': encodeURIComponent(file.name),
        'Content-Type': file.type || 'application/octet-stream',
      },
      body: buf,
    });
  },

  patchBook: (
    bookKey: string,
    patch: { title?: string; author?: string; description?: string; rating?: number; groupKey?: string },
  ) =>
    requestJson<CloudBook>(`/api/books/${encodeURIComponent(bookKey)}`, {
      method: 'PATCH',
      body: JSON.stringify(patch),
    }),

  deleteBook: (bookKey: string) =>
    requestJson<CloudBook>(`/api/books/${encodeURIComponent(bookKey)}`, {
      method: 'DELETE',
    }),

  restoreBook: (bookKey: string) =>
    requestJson<CloudBook>(`/api/books/${encodeURIComponent(bookKey)}/restore`, {
      method: 'POST',
    }),

  updateProgress: (
    bookKey: string,
    payload: { lastReadPosition: string; readingPercentage: number; chapterTitle?: string },
    opts?: { keepalive?: boolean },
  ) =>
    requestJson<CloudBook>(`/api/books/${encodeURIComponent(bookKey)}/progress`, {
      method: 'PATCH',
      body: JSON.stringify(payload),
      keepalive: opts?.keepalive,
    }),

  addReadingTime: (
    bookKey: string,
    payload: { deltaSeconds: number; date?: string; idempotencyKey?: string },
    opts?: { keepalive?: boolean },
  ) =>
    requestJson<{ ok: boolean; seq: number; totalReadingSeconds: number }>(
      `/api/books/${encodeURIComponent(bookKey)}/reading-time`,
      {
        method: 'POST',
        body: JSON.stringify(payload),
        keepalive: opts?.keepalive,
      },
    ),

  listBookNotes: (bookKey: string) =>
    requestJson<{ bookKey: string; latestSeq: number; notes: CloudNote[] }>(
      `/api/books/${encodeURIComponent(bookKey)}/notes`,
    ),

  listAllNotes: (params?: { bookKey?: string; q?: string; typePrefix?: string }) => {
    const sp = new URLSearchParams();
    if (params?.bookKey) sp.set('bookKey', params.bookKey);
    if (params?.q) sp.set('q', params.q);
    if (params?.typePrefix) sp.set('typePrefix', params.typePrefix);
    const qs = sp.toString();
    return requestJson<{ latestSeq: number; notes: CloudNote[] }>(
      `/api/notes${qs ? `?${qs}` : ''}`,
    );
  },

  createNote: (
    bookKey: string,
    payload: {
      type: string;
      cfi: string;
      content: string;
      chapter: string;
      color: string;
      readerNote?: string;
      replyTo?: string;
      referenceJson?: string;
    },
  ) =>
    requestJson<CloudNote>(`/api/books/${encodeURIComponent(bookKey)}/notes`, {
      method: 'POST',
      body: JSON.stringify(payload),
    }),

  updateNote: (
    noteKey: string,
    payload: {
      bookKey: string;
      color?: string;
      content?: string;
      chapter?: string;
      readerNote?: string;
    },
  ) =>
    requestJson<CloudNote>(`/api/notes/${encodeURIComponent(noteKey)}`, {
      method: 'PUT',
      body: JSON.stringify(payload),
    }),

  resolveNoteConflict: (
    noteKey: string,
    payload: { readerNote?: string; delete?: boolean },
  ) =>
    requestJson<CloudNote>(
      `/api/notes/${encodeURIComponent(noteKey)}/resolve-conflict`,
      {
        method: 'POST',
        body: JSON.stringify(payload),
      },
    ),

  deleteNote: (noteKey: string) =>
    requestJson<{ ok: boolean }>(`/api/notes/${encodeURIComponent(noteKey)}`, {
      method: 'DELETE',
    }),

  listGroups: () => requestJson<{ groups: CloudGroup[] }>('/api/groups'),

  createGroup: (name: string, parentKey = 'group:root') =>
    requestJson<CloudGroup>('/api/groups', {
      method: 'POST',
      body: JSON.stringify({ name, parentKey }),
    }),

  deleteGroup: (groupKey: string) =>
    requestJson<{ ok: boolean }>(`/api/groups/${encodeURIComponent(groupKey)}`, {
      method: 'DELETE',
    }),

  listTags: () => requestJson<{ tags: CloudTag[] }>('/api/tags'),

  createTag: (name: string, colorValue?: number) =>
    requestJson<CloudTag>('/api/tags', {
      method: 'POST',
      body: JSON.stringify({ name, colorValue }),
    }),

  setBookTags: (bookKey: string, tagKeys: string[]) =>
    requestJson<{ ok: boolean }>(`/api/books/${encodeURIComponent(bookKey)}/tags`, {
      method: 'PUT',
      body: JSON.stringify({ tagKeys }),
    }),

  listThemes: () => requestJson<{ themes: CloudTheme[] }>('/api/themes'),

  getStatistics: (today?: string) => {
    const qs = today ? `?today=${encodeURIComponent(today)}` : '';
    return requestJson<ReadingStatistics>(`/api/statistics${qs}`);
  },

  setReadingTime: (payload: { bookKey: string; date: string; seconds: number }) =>
    requestJson<{ ok: boolean; seq: number; bookKey: string; date: string; seconds: number }>(
      '/api/reading-time',
      {
        method: 'PATCH',
        body: JSON.stringify(payload),
      },
    ),

  deleteReadingTime: (bookKey: string, date: string) =>
    requestJson<{ ok: boolean; seq: number; bookKey: string; date: string; seconds: number }>(
      `/api/reading-time?bookKey=${encodeURIComponent(bookKey)}&date=${encodeURIComponent(date)}`,
      { method: 'DELETE' },
    ),

  getComicManifest: (bookKey: string) =>
    requestJson<ComicManifest>(`/api/comics/${encodeURIComponent(bookKey)}/manifest`),

  listAssets: (kind: 'font' | 'bgimg') =>
    requestJson<{ kind: string; items: CloudAssetItem[] }>(`/api/assets/${kind}`),

  uploadAsset: async (kind: 'font' | 'bgimg', file: File) => {
    const buf = await file.arrayBuffer();
    return requestJson<CloudAssetItem>(`/api/assets/${kind}`, {
      method: 'POST',
      headers: {
        'X-Filename': encodeURIComponent(file.name),
        'Content-Type': file.type || 'application/octet-stream',
      },
      body: buf,
    });
  },

  deleteAsset: (kind: 'font' | 'bgimg', name: string) =>
    requestJson<{ ok: boolean }>(`/api/assets/${kind}/${encodeURIComponent(name)}`, {
      method: 'DELETE',
    }),

  createBackup: () =>
    requestJson<{ ok: boolean; fileName: string; sizeBytes: number; latestSeq: number }>(
      '/api/admin/backup',
      { method: 'POST' },
    ),

  // ---- M4: Full-Library FTS5 Search ----
  searchLibrary: (params: { q: string; scope?: string; bookKey?: string; limit?: number }) => {
    const sp = new URLSearchParams();
    sp.set('q', params.q);
    if (params.scope) sp.set('scope', params.scope);
    if (params.bookKey) sp.set('bookKey', params.bookKey);
    if (params.limit) sp.set('limit', String(params.limit));
    return requestJson<{
      query: string;
      scope: string;
      count: number;
      hits: SearchHit[];
      status: SearchIndexStatus;
    }>(`/api/search?${sp.toString()}`);
  },

  getSearchStatus: () => requestJson<SearchIndexStatus>('/api/search/status'),

  reindexSearch: (force = false) =>
    requestJson<{ ok: boolean; booksProcessed: number; passagesIndexed: number } & SearchIndexStatus>(
      '/api/search/reindex',
      { method: 'POST', body: JSON.stringify({ force }) },
    ),

  // ---- M4: Masked Services Config & Cross-Device Preferences ----
  getServicesConfig: () => requestJson<CloudServicesConfig>('/api/services/config'),

  updateServicesConfig: (patch: Partial<CloudServicesConfig>) =>
    requestJson<{ ok: boolean; seq: number; config: CloudServicesConfig }>('/api/services/config', {
      method: 'PUT',
      body: JSON.stringify(patch),
    }),

  testAiProvider: (providerId?: string) =>
    requestJson<{ ok: boolean; latencyMs: number; model: string; preview: string }>(
      '/api/services/test-ai',
      { method: 'POST', body: JSON.stringify({ providerId }) },
    ),

  getAllPreferences: () =>
    requestJson<{ preferences: Record<string, { payload: Record<string, unknown>; hlc: string }> }>(
      '/api/preferences',
    ),

  patchPreferenceGroup: (group: string, payload: Record<string, unknown>) =>
    requestJson<{ ok: boolean; prefGroup: string; seq: number }>(
      `/api/preferences/${encodeURIComponent(group)}`,
      { method: 'PATCH', body: JSON.stringify(payload) },
    ),

  // ---- M4: AI Sessions, Companion Reading Data & SSE Streaming Proxy ----
  listAiSessions: (params?: { bookKey?: string; archived?: boolean }) => {
    const sp = new URLSearchParams();
    if (params?.bookKey) sp.set('bookKey', params.bookKey);
    if (params?.archived) sp.set('archived', 'true');
    const qs = sp.toString();
    return requestJson<{ sessions: AiSession[] }>(`/api/ai/sessions${qs ? `?${qs}` : ''}`);
  },

  upsertAiSession: (sessionId: string, session: Partial<AiSession>) =>
    requestJson<{ ok: boolean; seq: number; session: AiSession }>(
      `/api/ai/sessions/${encodeURIComponent(sessionId)}`,
      { method: 'PUT', body: JSON.stringify(session) },
    ),

  deleteAiSession: (sessionId: string) =>
    requestJson<{ ok: boolean; seq: number; sessionId: string }>(
      `/api/ai/sessions/${encodeURIComponent(sessionId)}`,
      { method: 'DELETE' },
    ),

  compressAiContext: (messages: Array<{ role: string; content: string }>, providerId?: string) =>
    requestJson<{ ok: boolean; summary: string }>('/api/ai/compress', {
      method: 'POST',
      body: JSON.stringify({ messages, providerId }),
    }),

  streamAiChat: async (
    payload: {
      sessionId?: string;
      sessionTitle?: string;
      bookKey?: string;
      scope?: string;
      chapterTitle?: string;
      chapterText?: string;
      selectedText?: string;
      selectedCfi?: string;
      rolePrompt?: string;
      skillPrompt?: string;
      providerId?: string;
      model?: string;
      messages: Array<{ role: string; content: string }>;
      persistMessages?: unknown[];
    },
    handlers: {
      onCitations?: (citations: AiCitation[]) => void;
      onDelta?: (chunk: string) => void;
      onDone?: (data: { text: string; citations: AiCitation[]; model?: string }) => void;
      onError?: (message: string) => void;
    },
    signal?: AbortSignal,
  ): Promise<void> => {
    const res = await fetch('/api/ai/chat/stream', {
      method: 'POST',
      credentials: 'include',
      headers: {
        'Content-Type': 'application/json',
        'X-Anx-Client': 'web',
      },
      body: JSON.stringify(payload),
      signal,
    });
    if (!res.ok) {
      let message = `HTTP ${res.status}`;
      try {
        const err = (await res.json()) as { message?: string };
        if (err.message) message = err.message;
      } catch {
        // ignore
      }
      handlers.onError?.(message);
      throw new Error(message);
    }
    const reader = res.body?.getReader();
    if (!reader) {
      throw new Error('Streaming response body unavailable');
    }
    const decoder = new TextDecoder();
    let buffer = '';
    let currentEvent = 'message';
    while (true) {
      const { value, done } = await reader.read();
      if (done) break;
      buffer += decoder.decode(value, { stream: true });
      const lines = buffer.split(/\r?\n/);
      buffer = lines.pop() ?? '';
      for (const line of lines) {
        if (!line.trim()) {
          currentEvent = 'message';
          continue;
        }
        if (line.startsWith('event:')) {
          currentEvent = line.slice(6).trim();
          continue;
        }
        if (line.startsWith('data:')) {
          const raw = line.slice(5).trim();
          if (!raw) continue;
          try {
            const parsed = JSON.parse(raw) as Record<string, unknown>;
            if (currentEvent === 'citations') {
              handlers.onCitations?.((parsed.citations as AiCitation[]) ?? []);
            } else if (currentEvent === 'delta') {
              handlers.onDelta?.(String(parsed.text ?? ''));
            } else if (currentEvent === 'done') {
              handlers.onDone?.({
                text: String(parsed.text ?? ''),
                citations: (parsed.citations as AiCitation[]) ?? [],
                model: parsed.model ? String(parsed.model) : undefined,
              });
            } else if (currentEvent === 'error') {
              handlers.onError?.(String(parsed.message ?? 'AI 请求失败'));
            }
          } catch {
            // ignore malformed SSE chunk
          }
        }
      }
    }
  },

  listReadingData: <T = Record<string, unknown>>(kind: string) =>
    requestJson<{ kind: string; items: Array<ReadingDataItem<T>> }>(
      `/api/reading-data/${encodeURIComponent(kind)}`,
    ),

  upsertReadingData: <T = Record<string, unknown>>(kind: string, itemKey: string, data: T) =>
    requestJson<{ ok: boolean; seq: number; kind: string; id: string; data: T }>(
      `/api/reading-data/${encodeURIComponent(kind)}/${encodeURIComponent(itemKey)}`,
      { method: 'PUT', body: JSON.stringify({ data }) },
    ),

  deleteReadingData: (kind: string, itemKey: string) =>
    requestJson<{ ok: boolean; seq: number; kind: string; id: string }>(
      `/api/reading-data/${encodeURIComponent(kind)}/${encodeURIComponent(itemKey)}`,
      { method: 'DELETE' },
    ),

  // ---- M4: Translation & Online TTS Proxies ----
  translateTexts: (payload: {
    texts: string[];
    bookKey?: string;
    sourceLang?: string;
    targetLang?: string;
    provider?: string;
    glossary?: Record<string, string>;
  }) =>
    requestJson<{
      provider: string;
      sourceLang: string;
      targetLang: string;
      cachedCount: number;
      translatedCount: number;
      translation: string;
      translations: string[];
    }>('/api/translate', {
      method: 'POST',
      body: JSON.stringify(payload),
    }),

  clearTranslateCache: () =>
    requestJson<{ ok: boolean }>('/api/translate/cache', { method: 'DELETE' }),

  synthesizeTts: async (payload: {
    text: string;
    voice?: string;
    speed?: number;
    format?: string;
  }): Promise<Blob> => {
    const res = await fetch('/api/tts/synthesize', {
      method: 'POST',
      credentials: 'include',
      headers: {
        'Content-Type': 'application/json',
        'X-Anx-Client': 'web',
      },
      body: JSON.stringify(payload),
    });
    if (!res.ok) {
      let code = 'tts_failed';
      let message = `HTTP ${res.status}`;
      try {
        const data = (await res.json()) as { error?: string; message?: string };
        if (data.error) code = data.error;
        if (data.message) message = data.message;
      } catch {
        // ignore
      }
      throw new ApiError(res.status, code, message);
    }
    return await res.blob();
  },
};

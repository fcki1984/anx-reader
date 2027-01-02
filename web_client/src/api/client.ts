import { forgetChatParts, pauseChatParts, verifyChatParts } from './chatDraftParts';
import { enabledSkills } from './skillSelection';
import { requireScene, stopOnSceneDisabled } from './scenePermissions';
import { memoryRequest, recordLastUse, reportMemory, settingsKey } from './personalMemory';
import { cancelCompression, cancelSessionCompression, compressionTurn, requestCompression } from './compaction';
import { operationId, readingOutbox, readingTab } from './readingOutbox';
import { readingState } from './readingState';
import { cloudAvailable, connectionEpoch, reportConnectionLoss, visitSignal } from './cloudConnection';
import { cloudState, isCloudBound } from './cloudState';
import type {
  AiCitation,
  ChatSelection,
  AiAccepted,
  AiChatMessage,
  AiTurn,
  TurnAssistanceRequest,
  AiTestDraft,
  ToolReceipt,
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
  PdfTextGaps,
  SearchHit,
  SearchIndexStatus,
  IndexPlan,
  IndexSchedule,
  PendingBook,
  SemanticStatus,
  SemanticAction,
} from './types';

export const libraryChangeEvent = 'anx:library-changed';
export const sessionCheckEvent = 'anx:check-session';
export const authChangeKey = 'anx:session-change';
if (typeof window !== 'undefined') {
  window.addEventListener(libraryChangeEvent, () => forgetChatParts());
  window.addEventListener('storage', (event) => {
    if (!event.key || event.key === authChangeKey) forgetChatParts();
  });
}
// Cookies are shared across tabs. Signal a recheck, never publish session data.
export function notifyOtherTabs() {
  try {
    localStorage.setItem(authChangeKey, String(Date.now()) + '-' + Math.random());
  } catch {
    // When storage is disabled, focus, SSE and the per-request checks still apply.
  }
}
export function libraryUrl(path: string) {
  const params = new URLSearchParams(currentLibrary);
  return path + (path.includes('?') ? '&' : '?') + params.toString();
}

export class ApiError extends Error {
  constructor(
    public readonly status: number,
    public readonly code: string,
    message: string,
  ) {
    super(message);
    if (status === 401 && code === 'unauthorized') {
      cancelCompression();
      forgetChatParts();
    }
    if (status === 409 && code === 'device_changed') {
      forgetChatParts();
      window.dispatchEvent(new Event(sessionCheckEvent));
    }
    if (status === 409 && code === 'library_changed') {
      window.dispatchEvent(new Event(libraryChangeEvent));
    }
  }
}

export function checkUploadSize(file: File) {
  if (file.size === 0) throw new ApiError(400, 'invalid_book', '文件为空。');
  if (file.size > Number.MAX_SAFE_INTEGER)
    throw new ApiError(400, 'upload_size_unrepresentable', '文件过大，浏览器无法精确核对大小。');
  if (!Number.isSafeInteger(file.size) || file.size < 0)
    throw new ApiError(400, 'invalid_size', '浏览器无法准确读取文件大小。');
}

let serverOffsetMs = 0;
let currentLibrary: { libraryId: string; generation: string } | undefined;
let chatDevice: string | undefined;
export function currentDeviceId() { return chatDevice; }
const chatIdentity = () => libraryStorageKey('chat.' + chatDevice);
export function libraryStorageKey(key: string) {
  return JSON.stringify([key, currentLibrary?.libraryId, currentLibrary?.generation]);
}

// Like native LocalBookChapter, a label belongs only to an exact edition
// and locator. A remote move or replacement must not show an old chapter.
const openedFiles = new Map<string, string>();
const chapterKey = (key: string) => libraryStorageKey('bookChapter.' + key);
if (typeof window !== 'undefined') window.addEventListener('anx:cloud-paused', () => {
  openedFiles.clear();
  pauseChatParts(!cloudAvailable() && currentLibrary && chatDevice ? chatIdentity() : undefined);
  cancelCompression();
});
export function shelfChapter(book: CloudBook): string {
  if (!book.fileSha256 || !book.lastReadPosition) return '';
  try {
    const cached = JSON.parse(cloudState.getItem(chapterKey(book.bookKey)) || 'null');
    if (cached?.file === book.fileSha256 && cached.position === book.lastReadPosition &&
        typeof cached.title === 'string') return cached.title;
  } catch {
    // An unavailable or malformed optional label must never block the shelf.
  }
  return '';
}

function libraryHeaders() {
  return {
    'X-Anx-Library': currentLibrary?.libraryId ?? '',
    'X-Anx-Generation': currentLibrary?.generation ?? '',
  };
}

export type UploadProgress = { loaded: number; elapsedMs: number; complete: boolean };

export function uploadFile<T>(url: string, file: Blob, headers: Record<string, string>,
  progress: (value: UploadProgress) => void, signal?: AbortSignal, method: 'PUT' | 'POST' = 'POST'): Promise<T> {
  if (!cloudAvailable()) return Promise.reject(new DOMException('云端连接已中断', 'AbortError'));
  signal = visitSignal(signal);
  // Upload progress measures bytes sent. Only a response confirms receipt.
  return new Promise((resolve, reject) => {
    const xhr = new XMLHttpRequest();
    const start = performance.now();
    const update = (loaded: number, complete: boolean) =>
      progress({ loaded, elapsedMs: performance.now() - start, complete });
    xhr.upload.onprogress = (e) => update(e.loaded, false);
    xhr.upload.onload = () => update(file.size, true);
    signal?.throwIfAborted();
    xhr.open(method, url);
    xhr.timeout = 10 * 60 * 1000;
    const abort = () => xhr.abort();
    signal?.addEventListener('abort', abort, { once: true });
    xhr.onloadend = () => signal?.removeEventListener('abort', abort);
    xhr.withCredentials = true;
    for (const [k, v] of Object.entries({ ...libraryHeaders(), 'X-Anx-Client': 'web', ...headers }))
      xhr.setRequestHeader(k, v);
    xhr.responseType = 'json';
    xhr.onload = () => {
      if (xhr.status === 401 && xhr.response?.error === 'unauthorized') {
        window.dispatchEvent(new Event(sessionCheckEvent));
      }
      if (xhr.status >= 200 && xhr.status < 300 && xhr.response) resolve(xhr.response);
      else reject(new ApiError(xhr.status, xhr.response?.error ?? 'request_failed',
        xhr.response?.message ?? '上传未确认'));
    };
    xhr.onerror = xhr.onabort = xhr.ontimeout = () =>
      reject(signal?.aborted ? signal.reason : new ApiError(0, 'upload_interrupted', '上传中断'));
    update(0, false);
    signal?.throwIfAborted();
    xhr.send(file);
  });
}

// The connection guard only owns library traffic. A cancelled operation or a
// provider's HTTP response is not evidence that the whole library is offline.
type LibraryTransport = (url: string, init: RequestInit) => Promise<Response>;
async function libraryFetch(url: string, init: RequestInit, send: LibraryTransport = fetch) {
  if (url.startsWith('/api/auth/') || url === '/api/health') return fetch(url, init);
  if (!cloudAvailable()) throw new DOMException('云端连接已中断', 'AbortError');
  const bound = isCloudBound();
  const signal = bound ? visitSignal(init.signal) : init.signal;
  try {
    const response = await send(url, { ...init, signal });
    signal?.throwIfAborted();
    return response;
  } catch (error) {
    if (bound && !signal?.aborted && error instanceof TypeError && isCloudBound())
      reportConnectionLoss();
    throw error;
  }
}

export async function requestJson<T>(url: string, init: RequestInit = {}, send?: LibraryTransport): Promise<T> {
  const method = (init.method ?? 'GET').toUpperCase();
  const headers = new Headers(init.headers);
  if (currentLibrary) for (const [k, v] of Object.entries(libraryHeaders())) headers.set(k, v);
  if (method !== 'GET' && method !== 'HEAD') {
    headers.set('X-Anx-Client', 'web');
    if (init.body && typeof init.body === 'string' && !headers.has('Content-Type')) {
      headers.set('Content-Type', 'application/json');
    }
  }
  const res = await libraryFetch(url, {
    ...init,
    method,
    headers,
    credentials: 'include',
  }, send);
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
    init.signal?.throwIfAborted();
    if (res.status === 401 && code === 'unauthorized' && url !== '/api/auth/me') {
      window.dispatchEvent(new Event(sessionCheckEvent));
    }
    throw new ApiError(res.status, code, message);
  }
  return (await res.json()) as T;
}

export function bookFileUrl(book: CloudBook): string {
  const rawBase = book.filePath.split('/').pop() || `book.${book.format || 'epub'}`;
  const safeBase = rawBase.includes('.') ? rawBase : `${rawBase}.${book.format || 'epub'}`;
  const version = book.fileSha256 ? '?v=' + encodeURIComponent(book.fileSha256) : '';
  return libraryUrl(`/api/books/${encodeURIComponent(book.bookKey)}/file/${encodeURIComponent(safeBase)}` + version);
}

export function bookCoverUrl(book: Pick<CloudBook, 'bookKey' | 'coverSha256'>): string {
  const version = book.coverSha256 ? '&v=' + encodeURIComponent(book.coverSha256) : '';
  return libraryUrl(`/api/books/${encodeURIComponent(book.bookKey)}/cover?variant=thumb` + version);
}

export function comicPageUrl(bookKey: string, index: number): string {
  return libraryUrl(`/api/comics/${encodeURIComponent(bookKey)}/page/${index}`);
}

const readingScope = () => currentLibrary && libraryStorageKey('reading.' + connectionEpoch());
export const readingCache = readingState(readingScope);
// Outbox transactions also check connectionEpoch. Recovery compares the
// stable identity across visits before inspecting any pre-disconnect tail.
export const outbox = readingOutbox(
  () => currentLibrary && chatDevice && libraryStorageKey('reading.' + chatDevice),
  requestJson,
  readingCache.confirm,
);

function saveChapter(key: string, file?: string, position?: string, title?: string) {
  if (file && position && title?.trim())
    cloudState.setItem(key, JSON.stringify({ file, position, title: title.trim() }));
}

export function recoverReading() {
  return outbox.recover(({ key, body }) => {
    if (typeof body?.fileSha256 === 'string' && typeof body.lastReadPosition === 'string' &&
        typeof body.chapterTitle === 'string')
      saveChapter(chapterKey(key), body.fileSha256, body.lastReadPosition, body.chapterTitle);
  });
}

function validateSession(value: Pick<AuthMe, 'libraryId' | 'generation' | 'deviceId'>) {
  if (![value?.libraryId, value?.generation, value?.deviceId].every((id) => typeof id === 'string' && id.trim())) {
    throw new ApiError(502, 'invalid_session_response', '登录状态未确认。');
  }
}

// Tool history belongs to the revision already on the server. Long timelines
// and their public progress are display data, never input to a new turn.
function sessionWriteBody(session: Partial<AiSession>) {
  return {
    ...session,
    contextSummaries: undefined,
    messages: session.messages?.map(
      ({ toolSteps: _steps, selection: _selection, selections: _selections, legacySelectionText: _legacy, readingOrigin: _origin, ...message }) => message,
    ),
  };
}

export const api = {
  health: () => requestJson<{ status: string; version: string; configured: boolean }>('/api/health'),

  me: async (signal?: AbortSignal) => {
    const started = Date.now();
    const me = await requestJson<AuthMe>('/api/auth/me', { signal });
    signal?.throwIfAborted();
    validateSession(me);
    if (
      currentLibrary &&
      (currentLibrary.libraryId !== me.libraryId || currentLibrary.generation !== me.generation)
    ) {
      throw new ApiError(409, 'library_changed', '书库已切换，请刷新页面。');
    }
    // Use server time for progress written during this visit.
    serverOffsetMs = me.serverTimeMs == null ? 0 : me.serverTimeMs - Math.round((started + Date.now()) / 2);
    if (chatDevice && chatDevice !== me.deviceId) forgetChatParts();
    chatDevice = me.deviceId;
    currentLibrary = { libraryId: me.libraryId, generation: me.generation };
    if (cloudAvailable()) verifyChatParts(chatIdentity());
    return me;
  },

  login: async (password: string) => {
    const result = await requestJson<{ mode: string; deviceId: string; libraryId: string; generation: string }>(
      '/api/auth/login',
      {
        method: 'POST',
        body: JSON.stringify({ password, mode: 'web' }),
        signal: AbortSignal.timeout(20000),
      },
    );
    validateSession(result);
    forgetChatParts();
    notifyOtherTabs();
    return result;
  },

  logout: async () => {
    await cloudState.flush();
    cancelCompression();
    const result = await requestJson<{ ok: boolean }>('/api/auth/logout', {
      method: 'POST',
      signal: AbortSignal.timeout(20000),
    });
    if (result?.ok !== true) throw new ApiError(502, 'invalid_session_response', '退出登录未确认。');
    outbox.clearInterrupted();
    currentLibrary = undefined;
    chatDevice = undefined;
    forgetChatParts();
    openedFiles.clear();
    notifyOtherTabs();
    return result;
  },

  listDevices: () => requestJson<{ currentDeviceId: string; devices: CloudDevice[] }>('/api/devices'),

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
    replacementScopes?: boolean;
    deleted?: boolean;
    groupKey?: string;
    tagKey?: string;
    format?: string;
    q?: string;
    sort?: string;
  }) => {
    const sp = new URLSearchParams();
    if (params?.replacementScopes) sp.set('replacementScopes', '1');
    if (params?.deleted) sp.set('deleted', '1');
    if (params?.groupKey) sp.set('groupKey', params.groupKey);
    if (params?.tagKey) sp.set('tagKey', params.tagKey);
    if (params?.format) sp.set('format', params.format);
    if (params?.q) sp.set('q', params.q);
    if (params?.sort) sp.set('sort', params.sort);
    const qs = sp.toString();
    const scope = readingScope();
    return requestJson<{ latestSeq: number; books: CloudBook[] }>(`/api/books${qs ? `?${qs}` : ''}`)
      .then((list) => {
        if (scope !== readingScope()) throw new DOMException('书库已切换', 'AbortError');
        const project = readingCache.view();
        return { ...list, books: list.books.map((book) => project(book, book.bookKey, list.latestSeq)) };
      });
  },

  getBook: async (bookKey: string) => {
    const key = chapterKey(bookKey);
    const scope = readingScope();
    const book = await requestJson<CloudBook>(`/api/books/${encodeURIComponent(bookKey)}`);
    if (scope !== readingScope()) throw new DOMException('书库已切换', 'AbortError');
    if (book.fileSha256) openedFiles.set(key, book.fileSha256);
    else openedFiles.delete(key);
    outbox.observeProgress(bookKey, book);
    return readingCache.view()(book, bookKey);
  },

  // Raw transport. The shelf queue chooses direct or resumable delivery
  // before invoking this endpoint and handles uncertain acknowledgements.
  importBookFile: async (
    file: File,
    groupKey?: string,
    repairKey?: string,
    progress?: (value: UploadProgress) => void,
    signal?: AbortSignal,
    uploadId?: string,
    groupCreatedAt?: string,
    cabinetPath?: string,
  ): Promise<CloudBook & { alreadyExists?: boolean; repaired?: boolean }> => {
    checkUploadSize(file);
    const sp = repairKey
      ? '?repairKey=' + encodeURIComponent(repairKey)
      : groupKey
        ? `?groupKey=${encodeURIComponent(groupKey)}`
        : '';
    const created = !repairKey && groupKey && groupCreatedAt !== undefined
      ? '&groupCreatedAt=' + encodeURIComponent(groupCreatedAt)
      : '';
    const cabinet = cabinetPath && !repairKey && groupKey
      ? '&cabinetPath=' + encodeURIComponent(cabinetPath) : '';
    const url = `/api/books/import${sp}${created}${cabinet}`;
    const headers: Record<string, string> = {
      'X-Filename': encodeURIComponent(file.name),
      'X-Anx-File-Size': String(file.size),
      'Content-Type': file.type || 'application/octet-stream',
    };
    if (chatDevice) headers['X-Anx-Device'] = chatDevice;
    if (uploadId) headers['X-Anx-Upload-Id'] = uploadId;
    return progress
      ? uploadFile<CloudBook>(url, file, headers, progress, signal)
      : requestJson<CloudBook>(url, { method: 'POST', headers, body: file, signal });
  },

  patchBook: (
    bookKey: string,
    patch: { title?: string; author?: string; description?: string; rating?: number; groupKey?: string },
  ) =>
    requestJson<CloudBook>(`/api/books/${encodeURIComponent(bookKey)}`, {
      method: 'PATCH',
      body: JSON.stringify(patch),
    }),

  deleteBook: (bookKey: string, version?: string) =>
    requestJson<CloudBook>(`/api/books/${encodeURIComponent(bookKey)}`, {
      headers: version ? { 'X-Anx-Delete-Version': encodeURIComponent(version) } : {},
      method: 'DELETE',
    }),

  restoreBook: (bookKey: string, version?: string) =>
    requestJson<CloudBook>(`/api/books/${encodeURIComponent(bookKey)}/restore`, {
      headers: version ? { 'X-Anx-Delete-Version': encodeURIComponent(version) } : {},
      method: 'POST',
    }),

  recordReadingOpen: (bookKey: string, fileSha256?: string) => outbox.save({
    kind: 'opened',
    key: bookKey,
    body: {
      readAt: new Date(Date.now() + serverOffsetMs).toISOString(),
      fileSha256,
    },
  }),

  updateProgress: async (
    bookKey: string,
    payload: { lastReadPosition: string; readingPercentage: number; chapterTitle?: string; fileSha256?: string },
  ) => {
    const key = chapterKey(bookKey);
    // Only the optional chapter label may look up a legacy caller’s file.
    // Writes must keep the edition captured by the actual reader.
    const file = payload.fileSha256 || openedFiles.get(key);
    const scope = readingScope();
    const confirmed = await outbox.updateProgress(bookKey, {
      ...payload, readAt: new Date(Date.now() + serverOffsetMs).toISOString(),
    });
    if (confirmed && scope === readingScope() && openedFiles.get(key) === file)
      saveChapter(key, file, payload.lastReadPosition, payload.chapterTitle);
  },

  addReadingTime: (bookKey: string, payload: { deltaSeconds: number; date: string; fileSha256?: string }) =>
    outbox.save({ kind: 'reading-time', key: bookKey, body: payload }),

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
    return requestJson<{ latestSeq: number; notes: CloudNote[] }>(`/api/notes${qs ? `?${qs}` : ''}`);
  },

  createNote: (
    bookKey: string,
    payload: {
      fileSha256?: string;
      type: string;
      cfi: string;
      content: string;
      chapter: string;
      color: string;
      readerNote?: string;
      replyTo?: string;
      isAi?: boolean;
      referenceJson?: string;
    },
    notes: CloudNote[] = [],
  ): Promise<void> => {
    if (payload.cfi && (payload.type === 'highlight' || payload.type === 'underline')) {
      const current = notes.find(
        (n) =>
          !n.isDeleted &&
          n.bookKey === bookKey &&
          n.type === payload.type &&
          n.cfi.trim() === payload.cfi.trim(),
      );
      if (current) {
        if (!outbox.connected()) return Promise.reject(Error('无法连接云库，未提交修改。'));
        if (current.pendingId) return Promise.reject(Error('请先核对正在修改的标注。'));
        if (current.color.toUpperCase() === payload.color.toUpperCase()) return Promise.resolve();
        return api.updateNote(current.noteKey, { bookKey, color: payload.color, fileSha256: payload.fileSha256 }, current.serverSeq, notes);
      }
    }
    return outbox.save({ kind: 'notes', key: bookKey, body: payload });
  },

  updateNote: (
    noteKey: string,
    payload: {
      bookKey: string;
      fileSha256?: string;
      color?: string;
      content?: string;
      chapter?: string;
      referenceJson?: string | null;
      readerNote?: string;
    },
    serverSeq: number,
    notes: CloudNote[] = [],
  ) => {
    return outbox.save({
      kind: 'edit',
      original: notes.find((n) => n.noteKey === noteKey),
      key: noteKey,
      body: payload,
      base: serverSeq,
    });
  },

  resolveNoteConflict: (
    noteKey: string,
    payload: { serverSeq: number; readerNote?: string; delete?: boolean; fileSha256?: string },
  ) =>
    requestJson<CloudNote>(`/api/notes/${encodeURIComponent(noteKey)}/resolve-conflict`, {
      method: 'POST',
      body: JSON.stringify(payload),
    }),

  deleteNote: async (noteKey: string, serverSeq: number, notes: CloudNote[] = [], entireNote = false) => {
    const original = notes.find((n) => n.noteKey === noteKey);
    if (original?.pendingId || original?.hasConflict) throw Error('请先核对正在修改的笔记。');
    const mark = original?.type === 'highlight' || original?.type === 'underline';
    await outbox.save({
      kind: mark && !entireNote ? 'remove-mark' : 'delete',
      original,
      key: noteKey,
      base: serverSeq,
      body: mark && entireNote ? { deleteHandwriting: true } : undefined,
    });
  },

  listGroups: () => requestJson<{ groups: CloudGroup[] }>('/api/groups'),

  createGroup: (name: string, shelf: 'book' | 'comic', parentKey = 'group:root') =>
    requestJson<CloudGroup>('/api/groups', {
      method: 'POST',
      body: JSON.stringify({ name, parentKey, shelf }),
    }),

  assignGroup: (group: CloudGroup, shelf: 'book' | 'comic') =>
    requestJson<CloudGroup>('/api/groups/' + encodeURIComponent(group.groupKey), {
      method: 'PATCH',
      body: JSON.stringify({ hlc: group.hlc, shelf }),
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

  setReadingTime: (payload: { bookKey: string; date: string; seconds: number; observedSeq?: number }) =>
    requestJson<{ ok: boolean; seq: number; bookKey: string; date: string; seconds: number; totalReadingSeconds?: number }>(
      '/api/reading-time',
      {
        method: 'PATCH',
        body: JSON.stringify(payload),
      },
    ),

  deleteReadingTime: (bookKey: string, date: string) =>
    requestJson<{ ok: boolean; seq: number; bookKey: string; date: string; seconds: number; totalReadingSeconds?: number }>(
      `/api/reading-time?bookKey=${encodeURIComponent(bookKey)}&date=${encodeURIComponent(date)}`,
      { method: 'DELETE' },
    ),

  getComicManifest: (bookKey: string) =>
    requestJson<ComicManifest>(`/api/comics/${encodeURIComponent(bookKey)}/manifest`),

  listAssets: (kind: 'font' | 'bgimg') =>
    requestJson<{ kind: string; items: CloudAssetItem[] }>(`/api/assets/${kind}`),

  uploadAsset: async (kind: 'font' | 'bgimg', file: File) => {
    checkUploadSize(file);
    return requestJson<CloudAssetItem>(`/api/assets/${kind}`, {
      method: 'POST',
      headers: {
        'X-Filename': encodeURIComponent(file.name),
        'X-Anx-File-Size': String(file.size),
        'Content-Type': file.type || 'application/octet-stream',
      },
      body: file,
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
  searchLibrary: (
    params: { q: string; scope?: string; bookKey?: string; limit?: number; offset?: number; semanticModel?: string; exact?: boolean },
    signal?: AbortSignal,
  ) => {
    signal?.throwIfAborted();
    const id = signal && operationId();
    const headers = id ? { 'X-Anx-Search-Id': id } : undefined;
    const visit = connectionEpoch();
    const cancel = () => {
      if (visit !== connectionEpoch()) return;
      void requestJson('/api/search/cancel', { method: 'POST', headers, keepalive: true }).catch(() => {});
    };
    signal?.addEventListener('abort', cancel, { once: true });
    return requestJson<{
      query: string;
      scope: string;
      count: number;
      total?: number;
      matchedBooks?: number;
      nextOffset?: number | null;
      hasMore?: boolean;
      hits: SearchHit[];
      status: SearchIndexStatus;
    }>('/api/search', { method: 'POST', headers, signal, body: JSON.stringify(params) })
      .finally(() => signal?.removeEventListener('abort', cancel));
  },

  previewSearchEpub: (
    hit: SearchHit, query: string, signal?: AbortSignal,
    offsets?: { beforeOffset?: number; afterOffset?: number },
  ) =>
    requestJson<{
      cfi: string | null;
      before: string;
      after: string;
      hasEarlier: boolean;
      hasLater: boolean;
      nextBeforeOffset?: number | null;
      nextAfterOffset?: number | null;
      quote?: string;
      occurrence?: number;
      totalOccurrences?: number;
    }>('/api/search/epub', {
      method: 'POST',
      signal,
      body: JSON.stringify({
        bookKey: hit.bookKey,
        fileSha256: hit.fileSha256,
        entityKey: hit.entityKey,
        anchor: hit.anchor,
        match: hit.snippet.match,
        query,
        ...offsets,
      }),
    }),

  importSemanticModel: (model: string, weights: File, tokenizer: File) =>
    requestJson<{ ok: boolean }>('/api/search/semantic/import/' + encodeURIComponent(model), {
      method: 'POST',
      body: new Blob([weights, tokenizer], { type: 'application/octet-stream' }),
    }),
  semanticStatus: (bookKey?: string) =>
    requestJson<SemanticStatus>('/api/search/semantic' + (bookKey ? '?bookKey=' + encodeURIComponent(bookKey) : '')),
  changeSemantic: (action: SemanticAction, model: string, bookKey?: string, options?: { batchSize?: number; selection?: Record<string, string> }) =>
    requestJson<SemanticStatus>('/api/search/semantic', {
      method: 'POST',
      body: JSON.stringify({ action, model, bookKey, ...options }),
    }),

  getSearchStatus: () => requestJson<SearchIndexStatus>('/api/search/status'),

  getIndexSchedule: () => requestJson<IndexSchedule>('/api/search/schedule'),
  saveIndexSchedule: (plan: IndexPlan) =>
    requestJson<IndexSchedule>('/api/search/schedule', { method: 'POST', body: JSON.stringify(plan) }),
  getPendingBooks: () => requestJson<{ books: PendingBook[] }>('/api/search/pending'),
  startKeywordIndex: (force = false, book?: PendingBook) =>
    requestJson<SearchIndexStatus>('/api/search/reindex', {
      method: 'POST',
      body: JSON.stringify({ background: true, force, bookKey: book?.bookKey, fileSha256: book?.fileSha256 }),
    }),

  getPdfTextGaps: (offset: number, signal?: AbortSignal) =>
    requestJson<{ books: PdfTextGaps[]; hasMore: boolean }>(`/api/search/pdf-gaps?offset=${offset}`, { signal }),

  reindexSearch: (force = false) =>
    requestJson<{ ok: boolean; booksProcessed: number; passagesIndexed: number } & SearchIndexStatus>(
      '/api/search/reindex',
      { method: 'POST', body: JSON.stringify({ force }) },
    ),

  // ---- M4: Masked Services Config & Cross-Device Preferences ----
  resetLockedServices: () =>
    requestJson<{ ok: boolean }>('/api/services/config/reset-locked', {
      method: 'POST',
      body: JSON.stringify({ confirmReset: true }),
    }),
  getServicesConfig: () => requestJson<CloudServicesConfig>('/api/services/config'),

  updateServicesConfig: (patch: Partial<CloudServicesConfig>) =>
    requestJson<{ ok: boolean; seq: number; config: CloudServicesConfig }>('/api/services/config', {
      method: 'PUT',
      body: JSON.stringify(patch),
    }),

  testAiProvider: (providerId?: string, revision?: number, draft?: AiTestDraft) =>
    requestJson<{ ok: boolean; latencyMs: number; model: string; preview: string }>('/api/services/test-ai', {
      method: 'POST',
      body: JSON.stringify({ providerId, revision, draft }),
    }),

  getWebAppearance: () =>
    requestJson<{ payload: Record<string, unknown> }>('/api/sync/preferences/web_appearance'),

  patchPreferenceGroup: (group: string, payload: Record<string, unknown>) =>
    requestJson<{ ok: boolean; prefGroup: string; seq: number }>(
      `/api/preferences/${encodeURIComponent(group)}`,
      { method: 'PATCH', body: JSON.stringify(payload) },
    ),

  // ---- M4: AI Sessions, Companion Reading Data & SSE Streaming Proxy ----
  resolveCitation: (ref: NonNullable<AiCitation['nativeRef']>) =>
    requestJson<AiCitation>('/api/ai/citation', { method: 'POST', body: JSON.stringify(ref) }),
  listAiSessions: (params?: { bookKey?: string; archived?: boolean }) => {
    const sp = new URLSearchParams();
    if (params?.bookKey) sp.set('bookKey', params.bookKey);
    if (params?.archived) sp.set('archived', 'true');
    const qs = sp.toString();
    return requestJson<{ sessions: AiSession[] }>(`/api/ai/sessions${qs ? `?${qs}` : ''}`);
  },

  cloneAiSession: (id: string, revision: number, tip: number) =>
    requestJson<{ session: AiSession; tip: number }>(
      `/api/ai/sessions/${encodeURIComponent(id)}/clone`,
      { method: 'POST', body: JSON.stringify({ revision, tip }) },
    ),

  upsertAiSession: (sessionId: string, session: Partial<AiSession>) =>
    requestJson<{ ok: boolean; seq: number; session: AiSession }>(
      `/api/ai/sessions/${encodeURIComponent(sessionId)}`,
      { method: 'PUT', body: JSON.stringify(sessionWriteBody(session)) },
    ),

  markProposal: (
    sessionId: string,
    proposalId: string,
    state: 'applied' | 'cancelled',
    grant?: string,
    bookKey?: string,
    revision?: number,
  ) =>
    requestJson<{ ok: boolean; memoryRevisions?: Record<string, string>; memoryTarget?: string }>('/api/ai/proposals', {
      method: 'POST',
      body: JSON.stringify({ sessionId, proposalId, state, grant, bookKey, revision }),
    }),

  deleteAiSession: (sessionId: string, revision: number) => {
    cancelSessionCompression(sessionId);
    return requestJson<{ ok: boolean; seq: number; sessionId: string; undo?: string }>(
      `/api/ai/sessions/${encodeURIComponent(sessionId)}?revision=${revision}`,
      { method: 'DELETE' },
    );
  },

  undoSessionDeletion: (id: string, seq: number, undo: string) =>
    requestJson<{ ok: boolean; seq: number; sessionId: string }>(
      '/api/ai/sessions/' + encodeURIComponent(id) + '/undo-delete',
      { method: 'POST', body: JSON.stringify({ seq, undo }) },
    ),

  compressAiContext: requestCompression,

  trySkill: async (method: string, sample: string, target: string, signal?: AbortSignal) => {
    requireScene('chat');
    return requestJson<{ answer: string }>('/api/ai/skill-trial', {
      method: 'POST', signal, body: JSON.stringify({ method, sample, target }),
    });
  },

  listAiTurns: (filter?: Record<string, string>) =>
    requestJson<{ turns: AiTurn[] }>('/api/ai/turns' + (filter ? '?' + new URLSearchParams(filter) : '')),
  readAiTurn: (submissionId: string, seq: number) =>
    requestJson<{ ok: boolean }>('/api/ai/turns/read', {
      method: 'POST', body: JSON.stringify({ submissionId, seq }),
    }),
  stopReply: (requestId: string) =>
    requestJson<{ ok: boolean }>('/api/ai/chat/stop', {
      method: 'POST',
      body: JSON.stringify({ requestId }),
    }),
  streamAiChat: async (
    payload: {
      submissionId?: string;
      sessionWrite?: Partial<AiSession>;
      submittedDraft?: { key: string; previous: string };
      initialTools?: string;
      thoughtWrite?: Record<string, unknown>;
      retryReadOnlyOf?: string;
      verifyTools?: (sessionId?: string) => boolean;
      sessionId?: string;
      sessionTitle?: string;
      bookKey?: string;
      scope?: string;
      chapterTitle?: string;
      chapterHref?: string;
      chapterText?: string;
      fromSearch?: boolean;
      selectedText?: string;
      selectedCfi?: string;
      selectedChapter?: string;
      selections?: ChatSelection[];
      thought?: { operationId: string; cfi: string; askAgainOf?: string };
      roleId?: string;
      useSkills?: boolean;
      skillIds?: string[];
      sameTurnSuggestions?: boolean;
      turnAssistance?: TurnAssistanceRequest;
      otherBooks?: { bookKey: string; fileSha256: string }[];
      bookDefault?: boolean;
      webDefault?: boolean;
      compressionDefault?: boolean;
      memoryDefaultRoute?: string | null;
      searchBook?: boolean;
      searchNotes?: boolean;
      webSearch?: string;
      webAgent?: string;
      webTarget?: string;
      grants?: string[];
      utcOffsetMinutes?: number;
      currentCfi?: string;
      fileSha256?: string | null;
      bookAgent?: string;
      bookTarget?: string;
      bookTrail?: string;
      webTrail?: string;
      revision?: number;
      chatTarget?: string;
      providerId?: string;
      model?: string;
      messages: Array<{ role: string; content: string }>;
      pinnedReferences?: string[];
      sendImage?: boolean;
      pdfImagePage?: number;
      retryMessageId?: string;
      persistMessages?: unknown[];
    },
    handlers: {
      onMemory?: (added: number | null) => void;
      onTrim?: (removed: number) => void;
      onToolSteps?: (steps: ToolReceipt[], resetText?: boolean) => void;
      onStarted?: (requestId: string) => void;
      onDispatch?: () => void;
      onAccepted?: (receipt: AiAccepted) => void;
      onCitations?: (citations: AiCitation[]) => void;
      onDelta?: (chunk: string) => void;
      onDone?: (data: {
        usage?: AiChatMessage['usage'];
        thoughtReply?: CloudNote;
        memoryCount?: number;
        revision?: number;
        messageId?: string;
        suggestions?: string[];
        interruption?: 'stopped' | 'interrupted';
        text: string;
        citations: AiCitation[];
        selection?: ChatSelection;
        selections?: ChatSelection[];
        legacySelectionText?: string;
        model?: string;
      }) => void;
      onError?: (message: string) => void;
    },
    signal?: AbortSignal,
  ): Promise<void> => {
    const scene = payload.thought ? 'inline' : 'chat';
    const sendingLibrary = settingsKey();
    const visit = connectionEpoch();
    const currentVisit = () => visit === connectionEpoch() && sendingLibrary === settingsKey();
    await cloudState.flush();
    if (signal?.aborted || !currentVisit()) throw new DOMException('已取消', 'AbortError');
    requireScene(scene);
    const compression = payload.sessionId && (payload.revision || payload.sessionWrite) && !payload.thought
      ? compressionTurn(payload.sessionId, {providerId:payload.providerId, model:payload.model, followDefault: payload.compressionDefault},
          payload.persistMessages?.filter((m) => (m as {role:string}).role === 'user').length)
      : undefined;
    const { memoryDefaultRoute, compressionDefault: _compressionDefault, verifyTools, ...request } = payload;
    if (request.sessionWrite) request.sessionWrite = sessionWriteBody(request.sessionWrite);
    const extract = payload.sessionId && (payload.revision || payload.sessionWrite) && !payload.thought &&
      !payload.retryMessageId;
    const memory = memoryRequest(memoryDefaultRoute, payload.sessionId, !!extract);
    const customSkills = payload.useSkills ? Object.fromEntries(
      Object.entries(enabledSkills()).filter(([id]) => !payload.skillIds || payload.skillIds.includes(id)),
    ) : undefined;
    // Saving a question, reading a chapter or flushing a thought can all wait
    // on I/O. Recheck the live library grants before dispatch.
    const toolsRequested = payload.grants?.length || payload.useSkills || payload.searchBook ||
      payload.searchNotes || payload.webSearch || payload.otherBooks?.length;
    if ((toolsRequested || verifyTools) && !verifyTools?.(payload.sessionId))
      throw new Error('对话设置或工具权限已变化，本次未请求模型。请核对后重新发送。');
    handlers.onDispatch?.();
    const res = await libraryFetch('/api/ai/chat/stream', {
      method: 'POST',
      credentials: 'include',
      headers: {
        'Content-Type': 'application/json',
        'X-Anx-Client': 'web',
        ...libraryHeaders(),
        'X-Anx-Tab': readingTab,
      },
      // The service reconstructs committed history from the exact revision.
      // Avoid uploading a whole transcript and a second copy of this image.
      body: JSON.stringify(
        payload.revision || payload.sessionWrite
          ? { ...request, ...memory, ...(payload.submissionId && payload.sessionId && !payload.thought ? { cloudMaintenance: true } : {}),
              recall:compression?.recall, customSkills, persistMessages: undefined, messages: payload.messages.slice(-1) }
          : { ...request, ...memory, customSkills },
      ),
      signal,
    });
    if (!res.ok) {
      let message = `HTTP ${res.status}`;
      let code = 'chat_failed';
      try {
        const err = (await res.json()) as { error?: string; message?: string };
        if (err.error) code = err.error;
        if (err.message) message = err.message;
      } catch {
        // ignore
      }
      // A proxy can lose the response after acceptance. The caller checks
      // the original submission ID before reporting an ambiguous failure.
      if (!payload.submissionId || res.status < 500) handlers.onError?.(message);
      throw new ApiError(res.status, code, message);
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
            if (currentEvent === 'started' && typeof parsed.requestId === 'string') {
              const id = parsed.requestId;
              const remove = stopOnSceneDisabled(scene, () => {
                if (!currentVisit()) return;
                void api.stopReply(id).catch((error) => {
                  if (currentVisit() && error?.code !== 'reply_finished')
                    handlers.onError?.('未能确认停止，请检查连接和会话记录。');
                });
              });
              void reader.closed.then(remove, remove);
              handlers.onAccepted?.(parsed as unknown as AiAccepted);
              handlers.onStarted?.(id);
            } else if (currentEvent === 'memory') {
              if (currentVisit() && payload.sessionId) reportMemory(payload.sessionId, parsed);
              if (!parsed.skipped) handlers.onMemory?.(typeof parsed.added === 'number' ? parsed.added : null);
            } else if (currentEvent === 'context' && typeof parsed.removed === 'number') {
              handlers.onTrim?.(parsed.removed);
            } else if (currentEvent === 'toolSteps' && Array.isArray(parsed.steps)) {
              handlers.onToolSteps?.(parsed.steps as ToolReceipt[], parsed.resetText === true);
            } else if (currentEvent === 'citations') {
              handlers.onCitations?.((parsed.citations as AiCitation[]) ?? []);
            } else if (currentEvent === 'delta') {
              handlers.onDelta?.(String(parsed.text ?? ''));
            } else if (currentEvent === 'done' || currentEvent === 'stopped') {
              if (currentEvent === 'done' && !signal?.aborted && currentVisit()) compression?.done(parsed);
              if (!signal?.aborted && !payload.thought && currentVisit() && payload.sessionId)
                recordLastUse(payload.sessionId, [],
                  typeof parsed.messageId === 'string' ? parsed.messageId : undefined,
                  typeof parsed.revision === 'number' ? parsed.revision : undefined, payload);
              handlers.onDone?.({
                usage: parsed.usage && typeof parsed.usage === 'object'
                  ? parsed.usage as AiChatMessage['usage'] : undefined,
                memoryCount: typeof parsed.memoryCount === 'number' ? parsed.memoryCount : undefined,
                ...(payload.thought && parsed.thoughtReply && typeof parsed.thoughtReply === 'object'
                  ? { thoughtReply: parsed.thoughtReply as CloudNote }
                  : {}),
                interruption:
                  parsed.interruption === 'interrupted' || parsed.interruption === 'stopped'
                    ? parsed.interruption
                    : undefined,
                revision: typeof parsed.revision === 'number' ? parsed.revision : undefined,
                messageId: typeof parsed.messageId === 'string' ? parsed.messageId : undefined,
                suggestions: Array.isArray(parsed.suggestions)
                  ? parsed.suggestions.filter((v): v is string => typeof v === 'string').slice(0, 3) : undefined,
                text: String(parsed.text ?? ''),
                citations: (parsed.citations as AiCitation[]) ?? [],
                ...(parsed.selection && typeof parsed.selection === 'object'
                  ? { selection: parsed.selection as ChatSelection }
                  : {}),
                ...(Array.isArray(parsed.selections) ? { selections: parsed.selections as ChatSelection[] } : {}),
                ...(typeof parsed.legacySelectionText === 'string'
                  ? { legacySelectionText: parsed.legacySelectionText }
                  : {}),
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

  legacyReading: () =>
    requestJson<{
      libraryId: string;
      items: Array<{
        kind: 'book_methods' | 'book_memories' | 'topics';
        id: string;
        versions: string[];
        source: string;
      }>;
    }>('/api/legacy-reading'),

  listReadingData: <T = Record<string, unknown>>(kind: string) =>
    requestJson<{ kind: string; items: Array<ReadingDataItem<T>> }>(
      `/api/reading-data/${encodeURIComponent(kind)}`,
    ),

  resolveReadingItem: (
    kind: 'roles' | 'skills' | 'memories' | 'chapters' | 'replacements' | 'glossaries',
    itemKey: string,
    revision: string,
    stamp: string,
  ) =>
    requestJson<{ ok: boolean; seq: number }>(
      `/api/reading-data/${kind}/${encodeURIComponent(itemKey)}/resolve`,
      {
        method: 'POST',
        headers: { 'X-Anx-Item-Revision': revision },
        body: JSON.stringify({ stamp }),
      },
    ),

  upsertReadingData: <T = Record<string, unknown>>(
    kind: string,
    itemKey: string,
    data: T,
    revision?: string,
  ) =>
    requestJson<{ ok: boolean; seq: number; kind: string; id: string; data: T; revision?: string }>(
      `/api/reading-data/${encodeURIComponent(kind)}/${encodeURIComponent(itemKey)}`,
      {
        method: 'PUT',
        headers: revision ? { 'X-Anx-Item-Revision': revision } : {},
        body: JSON.stringify({ data }),
      },
    ),

  deleteReadingData: (kind: string, itemKey: string, revision?: string) =>
    requestJson<{ ok: boolean; seq: number; kind: string; id: string }>(
      `/api/reading-data/${encodeURIComponent(kind)}/${encodeURIComponent(itemKey)}`,
      { method: 'DELETE', headers: revision ? { 'X-Anx-Item-Revision': revision } : {} },
    ),

  // ---- M4: Translation & Online TTS Proxies ----
  translateTexts: async (payload: {
    texts: string[];
    usage?: 'selection';
    cachedOnly?: boolean;
    scope?: string;
    bookKey?: string;
    sourceLang?: string;
    targetLang?: string;
    provider?: string;
    glossary?: Record<string, string>;
  }, signal?: AbortSignal) => {
    // The hub checks provider and scope against its live profile before
    // serving a miss. An unpinned request could otherwise fall back to AI.
    const provider = payload.provider?.trim().toLowerCase();
    if (payload.cachedOnly !== true && (!provider || provider === 'ai')) requireScene('translate');
    return requestJson<{
      provider: string;
      sourceLang: string;
      targetLang: string;
      cachedCount: number;
      translatedCount: number;
      failedIndices?: number[];
      parts?: { source: string; translation: string }[];
      translation: string;
      translations: string[];
    }>('/api/translate', {
      method: 'POST',
      signal,
      body: JSON.stringify(payload),
    });
  },

  clearTranslateCache: (bookKey?: string) =>
    requestJson<{ ok: boolean }>(
      '/api/translate/cache' + (bookKey === undefined ? '' : '?bookKey=' + encodeURIComponent(bookKey)),
      { method: 'DELETE' },
    ),

  explainSelection: async (text: string, bookKey: string, context?: string | { before: string; after: string }) => {
    requireScene('translate');
    return requestJson<{ explanation: string }>('/api/translate/explain', {
      method: 'POST',
      body: JSON.stringify({ text, bookKey, context, language: document.documentElement.lang || 'zh-CN' }),
    });
  },

  synthesizeTts: async (
    payload: {
      target?: { engine: string; baseUrl: string; model: string };
      text: string;
      voice?: string;
      speed?: number;
      pitch?: number;
      format?: string;
    },
    signal?: AbortSignal,
    servicesVersion?: number,
  ): Promise<Blob> => {
    const res = await libraryFetch('/api/tts/synthesize', {
      signal,
      method: 'POST',
      credentials: 'include',
      headers: {
        'Content-Type': 'application/json',
        'X-Anx-Client': 'web',
        ...libraryHeaders(),
        ...(servicesVersion === undefined ? {} : { 'X-Anx-Services-Version': String(servicesVersion) }),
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

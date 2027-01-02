export interface CloudBook {
  replacementScope?: string;
  convertedFromTxt?: boolean;
  bookKey: string;
  fileMd5?: string;
  fileSizeBytes?: number | null;
  fileSha256?: string | null;
  coverSha256?: string | null;
  format: string;
  title: string;
  author: string;
  description?: string | null;
  coverPath: string;
  filePath: string;
  rating: number;
  groupKey: string;
  createTimeIso: string;
  metaHlc: string;
  lastReadPosition: string;
  readingPercentage: number;
  lastReadAtIso?: string | null;
  progressUpdateTimeIso: string;
  progressHlc: string;
  isDeleted: boolean;
  deletedAtMs?: number | null;
  daysLeft?: number;
  deleteHlc?: string;
  serverSeq: number;
  latestSeq?: number; // Single-book snapshot, including independent time edits.
  totalReadingSeconds: number;
  noteCount: number;
  conflictNoteCount: number;
  tagKeys: string[];
  hasFile: boolean;
  hasCover: boolean;
}

export interface ConflictHead {
  hlc: string;
  nodeId: string;
  wallTimeMs: number;
  text: string | null;
}

export interface CloudNote {
  memoryCount?: number;
  /** Server-only display details of this AI reply. Excluded from note exports. */
  toolSteps?: ToolReceipt[];
  interruption?: 'stopped' | 'interrupted';
  pendingId?: string;
  noteKey: string;
  bookKey: string;
  cfi: string;
  type: string;
  content: string;
  chapter: string;
  color: string;
  styleHlc: string;
  readerNote?: string | null;
  readerNoteHlc: string;
  createTimeIso?: string | null;
  updateTimeIso: string;
  isDeleted: boolean;
  serverSeq: number;
  isThought: boolean;
  isAiThought: boolean;
  thoughtId?: string | null;
  replyTo?: string | null;
  hasConflict: boolean;
  conflictHeads?: ConflictHead[];
  referenceJson?: string | null;
}

export interface CloudGroup {
  groupKey: string;
  createTimeIso?: string | null;
  name: string;
  parentKey?: string | null;
  manualOrder?: string | null;
  shelf?: 'book' | 'comic' | 'mixed' | null;
  shelfOrders?: string | null;
  isDeleted: boolean;
  hlc: string;
}

export interface CloudTag {
  bookCount?: number;
  usageSeq?: number;
  tagKey: string;
  name: string;
  colorValue?: number | null;
  isDeleted: boolean;
  hlc: string;
}

export interface CloudTheme {
  themeKey: string;
  backgroundColor: string;
  textColor: string;
  backgroundImagePath: string;
  isDeleted: boolean;
  hlc: string;
}

export interface CloudDevice {
  deviceId: string;
  deviceName: string;
  platform: string;
  createdAtMs: number;
  lastSeenMs: number;
  revoked: boolean;
  revokedAtMs?: number | null;
}

export interface AuthMe {
  serverTimeMs?: number;
  deviceId: string;
  deviceName: string;
  platform: string;
  libraryId: string;
  generation: string;
  latestSeq: number;
}

export interface SyncChangeItem {
  fileSha256?: string;
  kind?: string;
  sessionId?: string;
  progressHlc?:string;
  progressUpdateTimeIso?: string;
  lastReadAtIso?: string;
  totalReadingSeconds?: number;
  sourceTab?: string;
  metadataChanged?: boolean;
  type: string;
  bookKey?: string;
  noteKey?: string;
  title?: string;
  lastReadPosition?: string;
  readingPercentage?: number;
  chapterTitle?: string;
  isDeleted?: boolean;
  hasConflict?: boolean;
}

export interface CloudSyncEvent {
  seq: number;
  sourceDevice: string;
  sourceName: string;
  changes: SyncChangeItem[];
  timestampMs: number;
}

export interface ReadingTimeEntry {
  bookKey: string;
  date: string;
  seconds: number;
}

export interface ReadingStatistics {
  latestSeq?: number;
  totalNotes?: number;
  thoughts?: number;
  annotations?: number;
  totalSeconds: number;
  todaySeconds?: number;
  activeDays?: number;
  currentStreakDays?: number;
  longestStreakDays?: number;
  byDate: Record<string, number>;
  byBook: Record<string, number>;
  entries?: ReadingTimeEntry[];
}

export interface ComicPageInfo {
  index: number;
  name: string;
  mimeType: string;
  sizeBytes: number;
  url: string;
}

export interface ComicManifest {
  bookKey: string;
  title: string;
  format: string;
  pageCount: number;
  etag: string;
  pages: ComicPageInfo[];
  unsupportedImages?: Record<string, number>;
}

export interface CloudAssetItem {
  name: string;
  sha256: string;
  sizeBytes: number;
  mimeType: string;
  url: string;
}

export interface SearchSnippet {
  pre: string;
  match: string;
  post: string;
}

export interface SearchHit {
  searchText?: string;
  searchOffset?: number;
  pdfRevision?: string;
  anchor?: string;
  matchOffset?: number;
  messageId?: string;
  answerId?: string;
  turn?: number;
  version?: number;
  start?: number;
  end?: number;
  role?: string;
  entityType: 'book' | 'passage' | 'note' | 'ai_session';
  entityKey: string;
  bookKey: string;
  title: string;
  chapter: string;
  locator: string;
  snippet: SearchSnippet;
  fileSha256?: string | null;
  coverSha256?: string | null;
  format?: string | null;
  preview?: string;
  sectionIndex: number;
  sectionTotal: number;
  rank: number;
}

export interface PdfTextGaps {
  bookKey: string;
  fileSha256: string;
  title: string;
  totalPages: number;
  gapPages: number;
  ranges: [number, number, 'empty' | 'sparse' | 'partial'][];
}

export interface SemanticModelStatus {
  key: string;
  id: string;
  title: string;
  dimensions: number;
  modelBytes: number;
  tokenizerBytes: number;
  downloading?: boolean;
  downloaded?: number;
  downloadError?: string;
  source: 'mounted' | 'imported' | 'missing';
  imported: boolean;
  available: boolean;
  readyBooks: number;
  unavailableBooks?: number;
  emptyBooks?: number;
  limitedBooks?: number;
  failedBooks?: number;
  unindexedBooks?: number;
  partialBooks?: number;
  staleBooks?: number;
  total: number;
  done: number;
  stored: number;
}
export interface SemanticStatus {
  batchSize?: number;
  runtime: boolean;
  selected: string;
  models: SemanticModelStatus[];
  books: number;
  running: boolean;
  paused: boolean;
  current?: string;
  failed: number;
  error?: string;
}
export type SemanticAction = 'batch' | 'download' | 'pauseDownload' | 'clearDownload' | 'select' | 'build' | 'rebuild' | 'clear' | 'pause' | 'remove';

export interface PendingBook {
  bookKey: string;
  title: string;
  fileSha256: string;
  state: 'missing' | 'stale';
}

export interface IndexPlan {
  revision: number;
  enabled: boolean;
  time: string;
  utcOffsetMinutes: number;
  mode: 'keywords' | 'semantic' | 'both';
}

export interface IndexSchedule extends IndexPlan {
  nextRunMs?: number;
  dueAtMs?: number;
  last?: {
    atMs: number;
    mode: IndexPlan['mode'];
    state: 'running' | 'complete' | 'interrupted' | 'partial' | 'failed' | 'busy' | 'modelUnavailable';
    keywords?: number;
    semantic?: number;
    keywordError?: boolean;
  };
}

export interface SearchIndexStatus {
  boundaryGapBooks?: number;
  unsupportedBooks?: number;
  unindexedBooks?: number;
  staleBooks?: number;
  pendingBooks?: number;
  unavailableBooks?: number;
  emptyBooks?: number;
  extractionFailedBooks?: number;
  pdfGapBooks?: number;
  pdfGapPages?: number;
  failedBooks?: number;
  limitedBooks?: number;
  indexing?: boolean;
  metadataPending?: boolean;
  indexError?: boolean;
  totalBooks: number;
  indexedBooks: number;
  totalPassages: number;
  lastIndexedAtMs: number;
}

export interface ServiceKeySlot {
  id: string;
  label?: string;
  enabled: boolean;
  hasApiKey?: boolean;
  key?: string;
}

export interface AiProviderConfig {
  prefix?: string;
  readonly endpointTag?: string;
  readonly legacyEndpoints?: Record<string, string>;
  enabled?: boolean;
  available?: boolean;
  primaryEnabled?: boolean;
  apiKeys?: ServiceKeySlot[];
  modelProtocols?: Record<string, AiProviderConfig['protocol']>;
  modelContextLimits?: Record<string, number>;
  id: string;
  name: string;
  protocol: 'openai' | 'responses' | 'anthropic' | 'gemini';
  baseUrl: string;
  model: string;
  models?: string[];
  temperature?: number;
  maxTokens?: number | null;
  contextLimit?: number;
  hasApiKey?: boolean;
  apiKeyPreview?: string;
  apiKey?: string;
  clearApiKey?: boolean;
}

export interface AiTestDraft {
  model: string;
  protocol: AiProviderConfig['protocol'];
  modelProtocol: AiProviderConfig['protocol'];
  baseUrl: string;
  key?: string;
  savedSlot?: string;
}

export interface TranslateServiceConfig {
  provider: 'ai' | 'deepl' | 'google' | 'microsoft' | 'custom';
  sourceLang: string;
  targetLang: string;
  baseUrl: string;
  region?: string;
  defaultMode: 'off' | 'parallel' | 'bilingual' | 'translation-only' | 'sentence';
  stackedMobile: boolean;
  effectiveBaseUrl?: string;
  effectiveProviderId?: string;
  effectiveProtocol?: string;
  effectiveModel?: string;
  hasApiKey?: boolean;
  apiKeyPreview?: string;
  apiKey?: string;
  clearApiKey?: boolean;
}

export interface TtsServiceConfig {
  engine: 'browser' | 'openai' | 'custom' | 'azure' | 'aliyun';
  instructions?: string;
  baseUrl: string;
  model: string;
  voice: string;
  speed: number;
  hasApiKey?: boolean;
  apiKeyPreview?: string;
  apiKey?: string;
  clearApiKey?: boolean;
}

export type AiScene = 'chat' | 'inline' | 'translate' | 'ocr' | 'title';
export type OptionalTask = 'bookAgent' | 'webAgent' | 'followUp' | 'memory' | 'compression';
export type OptionalModels = Partial<Record<OptionalTask, { id: string; model: string; effort?: string } | null>>;
export type SceneRoutes = Partial<Record<AiScene, { id: string; model: string } | null>>;
export interface CloudServicesConfig {
  revision?: number;
  rapidOcr?: { threads: 1 | 2 | 4 };
  mineru?: { baseUrl: string; hasApiKey?: boolean; apiKey?: string; clearApiKey?: boolean };
  search?: { baseUrl: string; hasApiKey?: boolean; apiKey?: string; clearApiKey?: boolean };
  semanticModel?: string;
  ai: {
    /** Only older configurations use a single default provider. */
    activeProviderId?: string;
    rpm?: number;
    scenes?: SceneRoutes;
    routes?: SceneRoutes;
    /** Historical picker hints are never a route or an authorization. */
    optionalModels?: OptionalModels;
    taskDefaults?: OptionalModels;
    efforts?: Partial<Record<AiScene, string>>;
    providers: AiProviderConfig[];
  };
  translate: TranslateServiceConfig;
  selectionTranslate?: TranslateServiceConfig | null;
  tts: TtsServiceConfig;
}

export interface AiCitation {
  entityKey?: string;
  anchor?: string;
  fileSha256?: string;
  pdfRevision?: string;
  format?: string;
  match?: string;
  matchOffset?: number;
  sectionIndex?: number;
  sectionTotal?: number;
  nativeRef?: { sessionId: string; revision: number; position: number; number: number };
  index: number;
  bookKey: string;
  bookTitle: string;
  chapter: string;
  locator: string;
  excerpt: string;
}

export interface ChatToolSource {
  kind: 'chat';
  sessionId: string;
  title: string;
  bookKey?: string;
  archived?: boolean;
  revision?: number;
  messageId: string;
  answerId?: string;
  role: 'user' | 'assistant';
  turn?: number;
  version?: number;
  start?: number;
  end?: number;
  textOffset?: number;
  nextTextOffset?: number;
  textComplete?: boolean;
}

export type ToolSource =
  | ChatToolSource
  | { kind: 'web'; title: string; url: string }
  | {
      kind: 'passage' | 'note' | 'thought' | 'reply' | 'bookmark';
      excerpt: string;
      index?: number;
      bookTitle?: string;
      chapter?: string;
    };

export interface ToolReceipt {
  /** Explicitly public assistant text between calls, never part of the final answer. */
  text?: string;
  viewIndex?: number;
  executor?: 'main' | 'agent';
  selectionIssue?: 'agent_format';
  retrieval?: 'keyword' | 'semantic' | 'hybrid' | 'none';
  indexStatus?: 'ready' | 'limited' | 'missing' | 'stale' | 'empty' | 'unavailable' | 'failed';
  bookTitle?: string;
  details?: ToolSource[];
  unreadableSessions?: number;
  name: string;
  skill?: string;
  skillName?: string;
  added?: string[];
  status: 'pending' | 'success' | 'failed' | 'skipped' | 'unknown';
  code?: string;
  message?: string;
  expression?: string;
  result?: number;
  returned?: number;
  total?: number;
  totalEntries?: number;
  offset?: number;
  covered?: number;
  skippedOrShortened?: number;
  shortened?: number;
  complete?: boolean;
  thoughtsDenied?: boolean;
  requiresConfirmation?: boolean;
  unchanged?: boolean;
  unchangedCount?: number;
  count?: number;
  truncated?: boolean;
  hasMore?: boolean;
  characters?: number;
  page?: number;
  originalPage?: boolean;
  firstPage?: number;
  lastPage?: number;
  totalPages?: number;
  firstSpine?: number;
  lastSpine?: number;
  sharedPage?: boolean;
  pageFallback?: boolean;
  textComplete?: boolean;
  unreadablePages?: number[];
}

export interface GenerationSettings {
  protocol: 'responses' | 'openai' | 'anthropic' | 'gemini';
  window: number;
  temperature?: number;
  temperatureRejected?: boolean;
  reportedTemperature?: number;
  maxOutputTokens?: number;
  automatic?: boolean;
  cacheKeySent?: boolean;
  cacheKeyRejected?: boolean;
}

export interface RequestUsage {
  totalTokens?: number;
  reasoningTokens?: number;
  inputTokens?: number;
  outputTokens?: number;
  cacheReadTokens?: number;
}

/** The passage on the original question, independent of citation previews. */
export interface ChatSelection extends Pick<AiCitation,
  'entityKey' | 'anchor' | 'match' | 'matchOffset' | 'format' | 'sectionIndex' | 'sectionTotal' | 'pdfRevision'> {
  bookTitle?: string;
  bookKey: string;
  fileSha256: string;
  locator: string;
  chapter: string;
  text: string;
}

export interface ReadingOrigin {
  fromSearch?: boolean;
  bookKey: string;
  fileSha256: string;
  scope: string;
  currentCfi?: string;
  chapterTitle?: string;
  chapterHref?: string;
  pdfImagePage?: number;
}

export interface AiChatMessage {
  readingOrigin?: ReadingOrigin;
  memoryCount?: number;
  toolSteps?: ToolReceipt[];
  quotedSelection?: boolean;
  selection?: ChatSelection;
  selections?: ChatSelection[];
  /** A verified full quote from an older question with no stored edition. */
  legacySelectionText?: string;
  /** Write-only. Discard once the server returns immutable attachment references. */
  upload?: string;
  reuseImageOf?: string;
  proposals?: unknown[];
  visualization?: unknown;
  parent?: number;
  internal?: boolean;
  images?: { sessionId: string; revision: number; position: number; part: number }[];
  missingImage?: boolean;
  usage?: RequestUsage & {
    firstTokenMs?: number;
    elapsedMs?: number;
    requestCount?: number;
    firstInputTokens?: number;
    firstCacheReadTokens?: number;
    lastInputTokens?: number;
    lastOutputTokens?: number;
    lastCacheReadTokens?: number;
    trimmedMessages?: number;
    chapterCharacters?: number;
    attachedCharacters?: number;
    chapterUnavailable?: boolean;
    outputLimited?: boolean;
    contextLimited?: boolean;
    compaction?: import('./compaction').CompressionReceipt;
    requests?: (RequestUsage & { request: number; generation?: GenerationSettings })[];
    searchRequests?: (RequestUsage & {
      request: number;
      task: 'book' | 'additional' | 'web';
      model: string;
    })[];
  };
  interruption?: 'stopped' | 'interrupted';
  id: string;
  role: 'user' | 'assistant' | 'system';
  content: string;
  citations?: AiCitation[];
  model?: string;
  timestampMs?: number;
}

export interface AiSession {
  /** The last actual destination. 7018 sessions may have no selection mode. */
  serviceId?: string;
  model?: string;
  modelSelection?: 'scene' | 'explicit';
  modelEndpoint?: string;
  leaves?: number[];
  continueFrom?: number;
  activeTip?: number;
  replying?: boolean;
  editMessageId?: string;
  customTags?: string[];
  generatedTags?: string[];
  id: string;
  bookKey?: string | null;
  title?: string;
  customTitle?: string;
  pinned?: boolean;
  archived?: boolean;
  roleId?: string;
  revision?: number;
  readOnly?: boolean;
  contextSummaries?: { throughId: string; text: string }[];
  contextSummary?: { throughId: string; text: string } | null;
  scope?: string;
  messages: AiChatMessage[];
  createdAtMs?: number;
  updatedAtMs?: number;
}

export interface ReadingDataItem<T = Record<string, unknown>> {
  revision?: string;
  id: string;
  data: T;
  hasConflict?: boolean;
  conflictVersions?: Array<{ stamp: string; data: T | null }>;
}

/** Pinned to the actual submission. Never stored in the public turn receipt. */
export interface TurnAssistanceRequest {
  titleFullTurn?: boolean;
  followUpFullTurn?: boolean;
  expectedTitleModel?: string;
  originalTitleModel?: string;
  titleTarget?: string;
  followUp?: string;
  followUpTarget?: string;
  followUpDefault?: boolean;
  followUpEffort?: string;
}

export interface AiTurn {
  /** Failed attempts without a persisted answer still have billable calls. */
  usage?: AiChatMessage['usage'];
  /** Post-response work is recorded against this particular answer. */
  compaction?: import('./compaction').CompressionReceipt;
  assistance?: {
    suggestions?: string[];
    unavailable?: ('title' | 'followUp')[];
    reasons?: Partial<Record<'title' | 'followUp', string>>;
  };
  draftConsumed?: boolean;
  session?: AiSession;
  thoughtNote?: CloudNote;
  submissionId: string;
  requestId: string;
  status: 'running' | 'done' | 'stopped' | 'failed' | 'interrupted';
  seq: number;
  updatedAtMs: number;
  unread: boolean;
  canStop: boolean;
  canRetryReadOnly?: boolean;
  retryToolNames?: string[];
  retryScope?: {
    library: boolean;
    otherBooks: { bookKey: string; fileSha256: string; title: string }[];
  };
  retryScopeIssue?: 'unavailable' | 'unknown';
  sessionId?: string;
  bookKey?: string;
  questionId?: string;
  messageId?: string;
  retryMessageId?: string;
  thoughtId?: string;
  operationId?: string;
  cfi?: string;
  revision?: number;
  text?: string;
  toolSteps?: ToolReceipt[];
  citations?: AiCitation[];
  error?: { stage: string; code: string; traceId?: string; message: string };
}

export interface AiAccepted {
  draftConsumed?: boolean;
  requestId: string;
  submissionId: string;
  revision?: number;
  session?: AiSession;
  thoughtNote?: CloudNote;
}

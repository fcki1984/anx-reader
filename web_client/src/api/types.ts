export interface CloudBook {
  bookKey: string;
  fileMd5?: string;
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
  progressUpdateTimeIso: string;
  progressHlc: string;
  isDeleted: boolean;
  deletedAtMs?: number | null;
  serverSeq: number;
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
  name: string;
  parentKey?: string | null;
  manualOrder?: string | null;
  isDeleted: boolean;
  hlc: string;
}

export interface CloudTag {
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
  deviceId: string;
  deviceName: string;
  platform: string;
  libraryId: string;
  latestSeq: number;
}

export interface SyncChangeItem {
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
}

export interface CloudAssetItem {
  name: string;
  sha256: string;
  sizeBytes: number;
  mimeType: string;
  url: string;
}

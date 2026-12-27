import type { CloudBook, CloudNote } from '../api/types';
import { decodePdfRegionAnchor, extractPdfPageNumber, parseComicProgress } from '../reader/locators';

export function describeNoteLocation(note: Pick<CloudNote, 'cfi' | 'chapter'>, book?: CloudBook): string {
  const fmt = book?.format?.toLowerCase();
  if (fmt === 'pdf' || note.cfi.startsWith('pdf-')) {
    const page = extractPdfPageNumber(note.cfi);
    const isRect = Boolean(decodePdfRegionAnchor(note.cfi));
    if (page != null) {
      return isRect ? `第 ${page} 页 · 区域批注` : `第 ${page} 页`;
    }
  }
  if (fmt === 'cbz' || note.cfi.startsWith('cbz:')) {
    const parsed = parseComicProgress(note.cfi);
    if (parsed.total > 0) return `第 ${parsed.page} / ${parsed.total} 页`;
  }
  return note.chapter || '';
}

export function exportNotesAsMarkdown(
  notes: CloudNote[],
  bookMap: Map<string, CloudBook>,
  mergeChapters = false,
  plain = false,
): string {
  const grouped = new Map<string, CloudNote[]>();
  for (const n of notes) {
    const list = grouped.get(n.bookKey) ?? [];
    list.push(n);
    grouped.set(n.bookKey, list);
  }

  const lines: string[] = [
    (plain ? '' : '# ') + 'Anx Reader 笔记导出',
    '',
    (plain ? '' : '> ') + `导出时间：${new Date().toLocaleString()} · 共 ${notes.length} 条`,
    '',
  ];

  for (const [bookKey, list] of grouped.entries()) {
    const book = bookMap.get(bookKey);
    const title = book?.title ?? bookKey;
    const author = book?.author ? ` — ${book.author}` : '';
    lines.push((plain ? '' : '## ') + title + author, '');

    let previousChapter = '';
    for (const n of list) {
      if (mergeChapters && n.chapter && n.chapter !== previousChapter) {
        lines.push((plain ? '' : '### ') + n.chapter, '');
        previousChapter = n.chapter;
      }
      const loc = describeNoteLocation(n, book);
      const badge =
        n.type === 'bookmark'
          ? '书签'
          : decodePdfRegionAnchor(n.cfi)
            ? '区域批注'
            : n.isThought || n.readerNote
              ? '想法'
              : '划线';
      const meta = [
        badge,
        mergeChapters && loc === n.chapter ? '' : loc,
        n.isThought && (n.isAiThought ? 'AI' : '我'),
        n.thoughtId && '#' + n.thoughtId,
        n.replyTo && '回复 #' + n.replyTo,
        n.updateTimeIso?.slice(0, 10),
      ]
        .filter(Boolean)
        .join(' · ');
      lines.push((plain ? '' : mergeChapters ? '#### ' : '### ') + meta);
      if (n.content) {
        lines.push(plain ? n.content : `> ${n.content.replace(/\n/g, '\n> ')}`);
      }
      if (n.readerNote) {
        lines.push('', n.readerNote);
      }
      if (n.referenceJson) lines.push('', '出处 ' + n.referenceJson);
      for (const head of n.conflictHeads ?? [])
        lines.push('', '待核对版本 · ' + head.nodeId + ' · ' + head.hlc, head.text ?? '（已删除）');
      lines.push('');
    }
  }

  return lines.join('\n');
}

export function exportNotesAsJson(notes: CloudNote[], bookMap: Map<string, CloudBook>): string {
  const first = bookMap.get(notes[0]?.bookKey);
  const single = first && notes.every((n) => n.bookKey === first.bookKey && !n.hasConflict);
  const payload = {
    ...(single
      ? {
          version: 1,
          book: {
            fileMd5: first.fileMd5 ?? null,
            title: first.title,
            author: first.author ?? '',
            fileSize: first.fileSizeBytes ?? null,
            fileName: first.filePath?.split(/[\\/]/).pop() || null,
          },
        }
      : {}),
    exportedAt: new Date().toISOString(),
    count: notes.length,
    notes: notes.map(({ pendingId, ...n }) => {
      const book = bookMap.get(n.bookKey);
      return {
        ...n,
        type:
          n.type === 'thought' && n.thoughtId
            ? ['thought', 'v1', n.isAiThought ? 'ai' : 'me', n.thoughtId, n.replyTo].filter(Boolean).join(':')
            : n.type,
        reference: n.referenceJson ? parseReference(n.referenceJson) : undefined,
        createTime: n.createTimeIso || null,
        updateTime: n.updateTimeIso,
        ...(pendingId ? { pending: true } : {}),
        bookTitle: book?.title ?? n.bookKey,
        bookAuthor: book?.author ?? '',
        format: book?.format ?? '',
        readerNote: n.readerNote ?? '',
        createTimeIso: n.createTimeIso ?? '',
      };
    }),
  };
  return JSON.stringify(payload, null, 2);
}

function escapeCsvCell(value: string): string {
  if (/^\s*[=+@-]/.test(value)) value = "'" + value;
  if (/[",\r\n]/.test(value)) {
    return `"${value.replace(/"/g, '""')}"`;
  }
  return value;
}

export function exportNotesAsCsv(notes: CloudNote[], bookMap: Map<string, CloudBook>): string {
  const header = [
    'Book Title',
    'Author',
    'Type',
    'Location',
    'Color',
    'Highlight',
    'Thought',
    'CFI',
    'Updated At',
    'Book Key',
    'Note Key',
    'Identity',
    'Thought ID',
    'Reply To',
    'Reference',
    'Conflict Versions',
  ];
  const rows = [header.map(escapeCsvCell).join(',')];
  for (const n of notes) {
    const book = bookMap.get(n.bookKey);
    const cols = [
      book?.title ?? n.bookKey,
      book?.author ?? '',
      n.type,
      describeNoteLocation(n, book),
      n.type === 'bookmark' ? n.color : `#${n.color.replace(/^#/, '')}`,
      n.content,
      n.readerNote ?? '',
      n.cfi,
      n.updateTimeIso,
      n.bookKey,
      n.noteKey,
      n.isAiThought ? 'AI' : '我',
      n.thoughtId,
      n.replyTo,
      n.referenceJson,
      n.hasConflict ? JSON.stringify(n.conflictHeads) : '',
    ];
    rows.push(cols.map((c) => escapeCsvCell(String(c ?? ''))).join(','));
  }
  // UTF-8 BOM for Excel CJK compatibility
  return `\uFEFF${rows.join('\r\n')}`;
}

function parseReference(value: string) {
  try {
    return JSON.parse(value);
  } catch {
    // Older malformed fields stay available in the raw archive.
    return undefined;
  }
}

export function matchNoteFile(raw: string, target: CloudBook) {
  const { book, notes, version = 1 } = JSON.parse(raw);
  if (
    !book ||
    version !== 1 ||
    !Array.isArray(notes) ||
    !notes.length ||
    notes.some((n) => !n || typeof n !== 'object')
  )
    throw new Error('请选择单书笔记 JSON（版本 1）。跨书归档不能导入一本书。');
  if (notes.some((n) => n.hasConflict)) throw new Error('文件中还有未核对的版本。请先解决冲突再导出。');
  const norm = (value?: string) => (value ?? '').trim().toLowerCase();
  const exact = !!norm(book.fileMd5) && norm(book.fileMd5) === norm(target.fileMd5);
  if (
    !exact &&
    (!norm(book.title) ||
      norm(book.title) !== norm(target.title) ||
      norm(book.author) !== norm(target.author))
  )
    throw new Error('文件指纹和书名作者都不匹配。请检查所选书籍。');
  return { book, notes, version, exact };
}

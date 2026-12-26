import type { CloudBook, CloudNote } from '../api/types';
import {
  decodePdfRegionAnchor,
  extractPdfPageNumber,
  parseComicProgress,
} from '../reader/locators';

export function describeNoteLocation(note: CloudNote, book?: CloudBook): string {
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
): string {
  const grouped = new Map<string, CloudNote[]>();
  for (const n of notes) {
    const list = grouped.get(n.bookKey) ?? [];
    list.push(n);
    grouped.set(n.bookKey, list);
  }

  const lines: string[] = [
    '# Anx Reader 笔记导出',
    '',
    `> 导出时间：${new Date().toLocaleString()} · 共 ${notes.length} 条`,
    '',
  ];

  for (const [bookKey, list] of grouped.entries()) {
    const book = bookMap.get(bookKey);
    const title = book?.title ?? bookKey;
    const author = book?.author ? ` — ${book.author}` : '';
    lines.push(`## ${title}${author}`, '');

    for (const n of list) {
      const loc = describeNoteLocation(n, book);
      const badge =
        n.type === 'bookmark'
          ? '书签'
          : decodePdfRegionAnchor(n.cfi)
            ? '区域批注'
            : n.isThought || n.readerNote
              ? '想法'
              : '划线';
      const meta = [badge, loc, n.updateTimeIso?.slice(0, 10)].filter(Boolean).join(' · ');
      lines.push(`### ${meta || '笔记'}`);
      if (n.content) {
        lines.push(`> ${n.content.replace(/\n/g, '\n> ')}`);
      }
      if (n.readerNote) {
        lines.push('', n.readerNote);
      }
      lines.push('');
    }
  }

  return lines.join('\n');
}

export function exportNotesAsJson(
  notes: CloudNote[],
  bookMap: Map<string, CloudBook>,
): string {
  const payload = {
    exportedAt: new Date().toISOString(),
    count: notes.length,
    notes: notes.map((n) => {
      const book = bookMap.get(n.bookKey);
      return {
        noteKey: n.noteKey,
        bookKey: n.bookKey,
        bookTitle: book?.title ?? n.bookKey,
        bookAuthor: book?.author ?? '',
        format: book?.format ?? '',
        type: n.type,
        color: n.color,
        chapter: n.chapter,
        cfi: n.cfi,
        content: n.content,
        readerNote: n.readerNote ?? '',
        hasConflict: n.hasConflict,
        createTimeIso: n.createTimeIso ?? '',
        updateTimeIso: n.updateTimeIso,
      };
    }),
  };
  return JSON.stringify(payload, null, 2);
}

function escapeCsvCell(value: string): string {
  if (/[",\r\n]/.test(value)) {
    return `"${value.replace(/"/g, '""')}"`;
  }
  return value;
}

export function exportNotesAsCsv(
  notes: CloudNote[],
  bookMap: Map<string, CloudBook>,
): string {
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
  ];
  const rows = [header.map(escapeCsvCell).join(',')];
  for (const n of notes) {
    const book = bookMap.get(n.bookKey);
    const cols = [
      book?.title ?? n.bookKey,
      book?.author ?? '',
      n.type,
      describeNoteLocation(n, book),
      `#${n.color.replace(/^#/, '')}`,
      n.content,
      n.readerNote ?? '',
      n.cfi,
      n.updateTimeIso,
    ];
    rows.push(cols.map((c) => escapeCsvCell(String(c ?? ''))).join(','));
  }
  // UTF-8 BOM for Excel CJK compatibility
  return `\uFEFF${rows.join('\r\n')}`;
}

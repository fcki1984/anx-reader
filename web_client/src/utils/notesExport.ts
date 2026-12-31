import type { CloudBook, CloudNote } from '../api/types';
import { decodePdfRegionAnchor, extractPdfPageNumber, parseComicProgress } from '../reader/locators';
import { parseReference as readReference } from '../reader/noteReference';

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

// Keep the first occurrence of each discussion in the chosen sort order.
// Only selected posts at the same passage in the same book may be relatives.
function* discussions(list: CloudNote[]) {
  const groups = new Map<string, CloudNote[]>();
  for (const post of list) {
    if (!post.isThought || !post.cfi) continue;
    const group = groups.get(post.cfi) ?? [];
    group.push(post);
    groups.set(post.cfi, group);
  }
  for (const post of list) {
    if (!post.isThought || !post.cfi) yield [post];
    else {
      const group = groups.get(post.cfi);
      if (group) yield group;
      groups.delete(post.cfi);
    }
  }
}

// An iterative walk also preserves orphans, cycles and duplicate imported IDs.
function* threadOrder(posts: CloudNote[]) {
  const byId = new Map<string, number>();
  for (const [i, post] of posts.entries()) {
    if (post.thoughtId) byId.set(post.thoughtId, byId.has(post.thoughtId) ? -1 : i);
  }
  const children = new Map<number, number[]>();
  for (const [i, post] of posts.entries()) {
    const parent = post.replyTo ? (byId.get(post.replyTo) ?? -1) : -1;
    const replies = children.get(parent) ?? [];
    replies.push(i);
    children.set(parent, replies);
  }
  const seen = new Set<number>();
  for (const root of [...(children.get(-1) ?? []), ...posts.keys()]) {
    const stack = [{ index: root, depth: 0 }];
    while (stack.length) {
      const { index, depth } = stack.pop()!;
      if (seen.has(index)) continue;
      seen.add(index);
      yield { post: posts[index], depth };
      const replies = children.get(index) ?? [];
      for (let j = replies.length - 1; j >= 0; j--) stack.push({ index: replies[j], depth: depth + 1 });
    }
  }
}

const oneLine = (text: string) => text.replace(/[\r\n]+/g, ' ');
function position(cfi: string) {
  const token = '`';
  const fence = token.repeat(1 + (cfi.match(/`+/g) ?? []).reduce((max, run) => Math.max(max, run.length), 0));
  const pad = fence.length > 1 ? ' ' : '';
  return fence + pad + oneLine(cfi) + pad + fence;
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
    lines.push((plain ? '' : '## ') + oneLine(title + author), '');

    let previousChapter = '';
    function passage(text: string, cfi: string, indent = '') {
      if (text) {
        for (const line of text.split(/\r\n?|\n/)) lines.push(indent + (plain ? '' : '> ') + line);
      }
      if (cfi) lines.push(indent + (plain ? '位置 ' + oneLine(cfi) : '> ' + position(cfi)));
    }
    for (const posts of discussions(list)) {
      const n = posts[0];
      if (mergeChapters && n.chapter && n.chapter !== previousChapter) {
        lines.push((plain ? '' : '### ') + oneLine(n.chapter), '');
      }
      previousChapter = n.chapter;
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
        !n.isThought && n.updateTimeIso?.slice(0, 10),
      ]
        .filter(Boolean)
        .join(' · ');
      lines.push((plain ? '' : mergeChapters ? '#### ' : '### ') + oneLine(meta));
      passage(n.content, n.cfi);
      lines.push('');
      for (const { post, depth } of threadOrder(posts)) {
        const indent = '  '.repeat(depth);
        const continuation = post.isThought ? indent + '  ' : indent;
        if (post.isThought) {
          const identity = post.isAiThought ? 'AI' : '我';
          const info = [
            plain ? identity : '**' + identity + '**',
            post.thoughtId && '#' + post.thoughtId,
            post.replyTo && '回复 #' + post.replyTo,
            post.replyTo && !depth && '上级未关联',
            post.updateTimeIso?.slice(0, 10),
          ]
            .filter(Boolean)
            .join(' · ');
          const value = post.readerNote ?? '';
          lines.push(
            indent +
              (plain ? '' : '- ') +
              oneLine(info) +
              '  ' +
              (plain ? value : value.replace(/\r\n?|\n/g, '\n' + continuation)),
          );
        } else if (post.readerNote) lines.push(post.readerNote);
        if (post.content && post.content !== n.content) {
          lines.push('');
          passage(post.content, post.cfi, continuation);
        }
        const reference = readReference(post.referenceJson);
        if (reference) {
          const label = ['出处', reference.bookTitle, reference.author, reference.chapter]
            .filter(Boolean)
            .join(' · ');
          lines.push('', continuation + oneLine(label));
          passage(reference.content, reference.cfi, continuation);
        } else if (post.referenceJson) lines.push('', continuation + '出处 ' + post.referenceJson);
        for (const head of post.conflictHeads ?? []) {
          lines.push(
            '',
            continuation + '待核对版本 · ' + head.nodeId + ' · ' + head.hlc,
            continuation + (head.text ?? '（已删除）'),
          );
        }
      }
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
    notes: notes.map(({ pendingId, toolSteps: _steps, interruption: _interruption, ...n }) => {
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
  if (/^[\t\r\n]|^[\s\u0000-\u001f\u200b]*[=+@＝＋＠－-]/u.test(value)) value = "'" + value;
  if (/[",;\r\n]/.test(value)) {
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
    // Keep the existing web columns and their order for older spreadsheets.
    'Created At',
    'Chapter',
    'Related Book',
    'Related Author',
    'Related Chapter',
    'Related Content',
    'Related Position',
  ];
  const rows = [header.map(escapeCsvCell).join(',')];
  for (const n of notes) {
    const book = bookMap.get(n.bookKey);
    const reference = readReference(n.referenceJson);
    const cols = [
      book?.title ?? n.bookKey,
      book?.author ?? '',
      n.type,
      describeNoteLocation(n, book),
      n.type === 'bookmark' ? n.color : n.color ? `#${n.color.replace(/^#/, '')}` : '',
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
      n.createTimeIso,
      n.chapter,
      reference?.bookTitle,
      reference?.author,
      reference?.chapter,
      reference?.content,
      reference?.cfi,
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

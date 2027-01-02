import type { AiCitation } from '../api/types';

// Match the inline Markdown dialect in lib/service/ai/interactive_reply.dart.
// Keep the original message untouched for copy, history and older clients.
const titles = { pick: '选择话题', compare: '对照出处', mindmap: '思维导图', cards: '学习卡片' };
export type Item = { text: string; depth: number; answer?: string };
export type ListBlock = { kind: keyof typeof titles; title: string; items: Item[] };
type Block = { kind: 'file'; name: string; text: string } | { kind: 'markdown'; text: string } | { kind: 'text'; text: string } | ListBlock;

// A duplicate evidence number is ambiguous, including in imported chats.
// Keep that number unavailable even if a third record has the same index.
export function citationIndex(citations?: AiCitation[]) {
  const sources = new Map<number, AiCitation | null>();
  if (!Array.isArray(citations)) return sources;
  for (const citation of citations) {
    const id = citation?.index;
    if (!Number.isSafeInteger(id) || id < 1) continue;
    sources.set(id, sources.has(id) ? null : citation);
  }
  return sources;
}

export function citationNumbers(text: string) {
  const result = new Set<number>();
  const plain = text.replace(/(`+)[^`]*?\1/g, ' ');
  const pattern =
    /(?<![!\\])\[\s*(?:(sources?|来源|來源|出处|出處)(?:\s*[:：]\s*|\s+))?([1-9][^\[\]\n]*)\](?!\(|:)/gi;
  for (const [, label, raw] of plain.matchAll(pattern)) {
    const group = label ? raw.replace(/[（(][^()（）]+[）)]/g, ' ') : raw;
    const values = group.split(/[,，、]/).map(value => value.trim());
    if (!values.every(value => /^[1-9]\d*$/.test(value))) continue;
    for (const value of values) {
      const id = Number(value);
      if (Number.isSafeInteger(id)) result.add(id);
    }
  }
  return [...result];
}

function list(kind: ListBlock['kind'], body: string): ListBlock | undefined {
  let title: string | undefined;
  const items: Item[] = [];
  for (const raw of body.split('\n')) {
    const line = raw.trimEnd();
    if (!line) continue;
    if (!items.length && title === undefined && line.startsWith('# ')) {
      title = line.slice(2).trim();
      continue;
    }
    const match = /^( *)- +(.+)$/.exec(line);
    if (!match) return;
    const depth = match[1].length / 2;
    if (
      !Number.isInteger(depth) ||
      depth > (items.at(-1)?.depth ?? -1) + 1 ||
      (depth && kind !== 'mindmap')
    )
      return;
    const text = match[2].trim();
    if (kind === 'cards') {
      const split = text.indexOf('=>');
      if (split < 1 || !text.slice(0, split).trim() || !text.slice(split + 2).trim()) return;
      items.push({ depth, text: text.slice(0, split).trim(), answer: text.slice(split + 2).trim() });
    } else items.push({ text, depth });
  }
  if (items.length) return { kind, title: title ?? titles[kind], items };
}

// Only explicitly named Markdown fences are files. A plain markdown
// example stays code. Do not fetch a URL or interpret a path as a file.
function markdownFile(info: string) {
  const match = /^(?:(?:markdown|md)\s+)?(?:(?:filename|title)=)?(?:"([^"]+)"|'([^']+)'|(\S+))$/i.exec(info);
  if (!match) return;
  const name = match[1] ?? match[2] ?? match[3];
  return /^[^/\\<>:"|?*\x00-\x1f]{1,240}\.(?:md|markdown)$/i.test(name) ? name : undefined;
}

export function replyBlocks(text: string, interactive = true): Block[] {
  if (!text.includes('```') && !text.includes('~~~')) return [{ kind: 'markdown', text }];
  const fence = /^ {0,3}(`{3,}|~{3,})(.*)$/;
  const lines = text.replaceAll('\r\n', '\n').split('\n');
  const blocks: Block[] = [];
  let start = 0;
  const markdown = (end: number) => {
    const content = lines.slice(start, end).join('\n');
    if (content.trim()) blocks.push({ kind: 'markdown', text: content });
  };
  for (let i = 0; i < lines.length; i++) {
    const opening = fence.exec(lines[i]);
    if (!opening) continue;
    const begin = i;
    const kind = opening[2].trim();
    // Skip ordinary code in one pass, including fenced examples inside it.
    for (i++; i < lines.length; i++) {
      const end = fence.exec(lines[i]);
      if (end && end[1].startsWith(opening[1]) && !end[2].trim()) break;
    }
    const name = markdownFile(kind);
    if (name && i < lines.length) {
      markdown(begin);
      blocks.push({ kind: 'file', name, text: lines.slice(begin + 1, i).join('\n') });
      start = i + 1;
      continue;
    }
    if (!interactive || opening[1] !== '```' || !Object.hasOwn(titles, kind)) continue;
    markdown(begin);
    const body = lines.slice(begin + 1, i).join('\n');
    const valid = i < lines.length && list(kind as ListBlock['kind'], body);
    blocks.push(valid || { kind: 'text', text: body || lines.slice(begin, i + 1).join('\n') });
    start = i + 1;
  }
  markdown(lines.length);
  return blocks;
}

export function cardExport({ title, items }: ListBlock, csv: boolean) {
  if (!csv)
    return [
      '# ' + title,
      ...items.map(({ text, answer }, i) => '## ' + (i + 1) + '. ' + text + '\n\n**Answer:** ' + answer),
    ].join('\n\n');
  const quote = (v: string) => '"' + v.replaceAll('"', '""') + '"';
  return [
    'Front,Back,Tags',
    ...items.map(({ text, answer }) => [text, answer!, title.replace(/\s+/g, '_')].map(quote).join(',')),
  ].join('\n');
}

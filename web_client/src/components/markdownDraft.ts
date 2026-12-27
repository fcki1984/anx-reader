// Port of widgets/markdown/markdown_document.dart. Both the DOM and Dart
// index strings by UTF-16 code unit. The draft always contains the source.
type Inline = 'normal' | 'marker' | 'bold' | 'italic' | 'strike' | 'code';
type Run = { raw: number; offset: number; text: string; heading: number; quote: boolean; inline: Inline };
type Mark = { start: number; innerStart: number; innerEnd: number; end: number };
export type Selection = { start: number; end: number; direction?: 'forward' | 'backward' | 'none' };
export const caret = (start: number): Selection => ({ start, end: start });
const prefix = /^ {0,3}(#{1,6}(?=[ \t]+\S)[ \t]+|>+|(?:[-+*]|\d{1,9}[.)])(?=[ \t]))/;
const inline =
  /\\[!-/:-@\[-`{-~]|(`+)(.+?)\1(?!`)|\*\*(?!\s)[^*]+?(?<!\s)\*\*|__(?!\s)[^_]+?(?<!\s)__|~~(?!\s)[^~]+?(?<!\s)~~|(?<!\*)\*(?![\s*])[^*]+?(?<!\s)\*(?!\*)|(?<!\w)_(?!\s)[^_]+?(?<!\s)_(?!\w)/;
const fence = /^ {0,3}(`{3,}|~{3,})/;

function mapSelection(s: Selection, translate: (n: number, left: boolean) => number): Selection {
  return { ...s, start: translate(s.start, false), end: translate(s.end, s.end > s.start) };
}

export class MarkdownDraft {
  readonly runs: Run[] = [];
  readonly visible: string;
  readonly raw: string;
  private marks: Mark[] = [];

  constructor(text: string, source = false) {
    this.raw = text;
    if (!source) this.parse();
    this.visible = source ? text : this.runs.map((r) => r.text).join('');
  }

  private parse() {
    const raw = this.raw;
    let offset = 0;
    let heading = 0,
      quote = false;
    const append = (start: number, end: number, inline: Inline = 'normal', replacement?: string) => {
      if (end <= start) return;
      const text = replacement ?? raw.slice(start, end);
      this.runs.push({ raw: start, offset, text, heading, quote, inline });
      offset += text.length;
    };
    const lines = raw.split('\n');
    let start = 0,
      unfinished = false;
    for (let i = 0; i < lines.length; i++) {
      const line = lines[i],
        end = start + line.length;
      const marker = fence.exec(line)?.[1];
      if (marker && !unfinished) {
        let close = i + 1,
          at = end + 1;
        while (close < lines.length) {
          const candidate = lines[close].trim();
          if (candidate.startsWith(marker) && !candidate.replaceAll(marker[0], '')) break;
          at += lines[close++].length + 1;
        }
        if (close < lines.length && at > end + 2) {
          const last = at + lines[close].length;
          this.marks.push({ start, innerStart: end + 1, innerEnd: at - 1, end: last });
          append(end + 1, at - 1, 'code');
          if (last < raw.length) append(last, last + 1);
          start = last + 1;
          i = close;
          continue;
        }
        unfinished = true;
      }
      if (unfinished) append(start, end, 'code');
      else {
        let cursor = start;
        const pre = prefix.exec(line);
        if (pre) {
          cursor += pre[0].length;
          const token = pre[1];
          if (token.startsWith('#')) {
            heading = token.trim().length;
            this.marks.push({ start, innerStart: cursor, innerEnd: end, end });
          } else {
            quote = token.startsWith('>');
            append(
              start,
              cursor,
              'marker',
              pre[0].slice(0, -token.length) +
                (quote ? '│'.repeat(token.length) : token.length === 1 ? '•' : token),
            );
          }
        }
        const tokens = new RegExp(inline, 'g');
        tokens.lastIndex = cursor - start;
        for (const m of line.matchAll(tokens)) {
          const value = m[0],
            a = start + m.index,
            b = a + value.length;
          const kind: Inline =
            value[0] === '\\'
              ? 'normal'
              : m[1]
                ? 'code'
                : value.startsWith('~~')
                  ? 'strike'
                  : /^(\*\*|__)/.test(value)
                    ? 'bold'
                    : 'italic';
          const width = m[1]?.length ?? (kind === 'strike' || kind === 'bold' ? 2 : 1);
          const innerEnd = kind === 'normal' ? b : b - width;
          append(cursor, a);
          this.marks.push({ start: a, innerStart: a + width, innerEnd, end: b });
          append(a + width, innerEnd, kind);
          cursor = b;
        }
        append(cursor, end);
      }
      heading = 0;
      quote = false;
      if (end < raw.length) append(end, end + 1);
      start = end + 1;
    }
  }

  private rawOffset(i: number, left = false) {
    if (!this.runs.length) return i;
    for (const run of this.runs) {
      const end = run.offset + run.text.length;
      if (i < end || (left && i === end)) return run.raw + i - run.offset;
    }
    return this.raw.length;
  }

  toRaw(s: Selection) {
    return mapSelection(s, (i, left) => this.rawOffset(i, left));
  }
  toView(s: Selection) {
    return mapSelection(s, (i) => {
      if (!this.runs.length) return i;
      for (const run of this.runs) {
        if (i <= run.raw + run.text.length) return run.offset + Math.max(0, i - run.raw);
      }
      return this.visible.length;
    });
  }

  // Anchor the diff to the pre-edit range, including replacing a selection
  // with a different heading level whose visible text happens to be identical.
  edit(incoming: string, old: Selection, next: Selection, prior = this.toRaw(old)) {
    const { raw, visible } = this;
    if (!incoming) return { raw: '', selection: caret(0) };
    let a = 0,
      b = visible.length,
      c = incoming.length;
    if (
      old.end > old.start &&
      incoming.length >= visible.length - old.end + old.start &&
      incoming.startsWith(visible.slice(0, old.start)) &&
      incoming.endsWith(visible.slice(old.end))
    ) {
      a = old.start;
      b = old.end;
      c -= visible.length - b;
    } else {
      while (a < old.start && a < next.end && a < b && visible[a] === incoming[a]) a++;
      while (b > a && c > a && visible[b - 1] === incoming[c - 1]) {
        b--;
        c--;
      }
      while (a < b && a < c && visible[a] === incoming[a]) a++;
    }
    const added = incoming.slice(a, c);
    let start = this.rawOffset(a);
    if (a === b && old.start === a && old.end === a && prior.start === this.rawOffset(a, true))
      start = prior.start;
    let end = a === b ? start : this.rawOffset(b, true);
    let before = '',
      after = '';
    if (a < b)
      for (const mark of this.marks) {
        if (
          end === mark.start &&
          mark.end === mark.innerEnd &&
          raw[mark.start] !== '\\' &&
          !added.endsWith('\n')
        )
          end = mark.innerStart;
        if (start >= mark.innerEnd || end <= mark.innerStart) continue;
        if (start <= mark.innerStart && end >= mark.innerEnd) {
          const replacing =
            start === mark.innerStart &&
            end === mark.innerEnd &&
            added &&
            !prefix.test(added) &&
            !inline.test(added) &&
            raw[mark.start] !== '\\';
          if (!replacing) {
            start = Math.min(start, mark.start);
            end = Math.max(end, mark.end);
          }
        } else if (start < mark.innerStart && mark.end > mark.innerEnd)
          after += raw.slice(mark.start, mark.innerStart);
        else if (end > mark.innerEnd) before = raw.slice(mark.innerEnd, mark.end) + before;
      }
    const updated = raw.slice(0, start) + before + added + after + raw.slice(end);
    const selection = mapSelection(next, (i, left) =>
      i < a
        ? this.rawOffset(i, left)
        : i <= c
          ? start + before.length + i - a
          : this.rawOffset(i - c + b, left) + updated.length - raw.length,
    );
    return { raw: updated, selection };
  }
}

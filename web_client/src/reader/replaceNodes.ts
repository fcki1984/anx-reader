export interface DisplayRule {
  find: string;
  replacement: string;
  book: string | null;
  regex: boolean;
  translation: boolean;
  enabled?: boolean;
}

export type DisplayEdit = [number, string, number[][]];

// Same sparse, UTF-16 boundary map as native replaceForDisplay. Foliate uses
// the passes in reverse to locate the original text for selections and notes.
export function replaceNodes(input: string[], rules: DisplayRule[]): DisplayEdit[] {
  const result: DisplayEdit[] = [];
  let budget = 100000,
    growth = 2000000;
  const patterns = rules.map(
    (r) => new RegExp(r.regex ? r.find : r.find.replace(/[.*+?^${}()|[\]\\]/g, '\\$&'), 'gmu'),
  );
  input.forEach((source, index) => {
    let text = source;
    const passes: number[][] = [];
    rules.forEach((r, i) => {
      const edits: number[] = [];
      let delta = 0;
      const parts: string[] = [];
      let end = 0;
      for (const m of text.matchAll(patterns[i])) {
        if (--budget < 0) throw Error('Too many replacements');
        const value = r.regex
          ? r.replacement.replace(/\$(\d+|\$)/g, (_, n: string) => {
              if (n === '$') return '$';
              if (+n >= m.length) throw Error('Invalid capture group');
              return m[+n] ?? '';
            })
          : r.replacement;
        const diff = value.length - m[0].length;
        if (diff > 0 && (growth -= diff) < 0) throw Error('Replacement too large');
        const start = m.index!;
        parts.push(text.slice(end, start), value);
        end = start + m[0].length;
        if (diff) edits.push(start, end, start + delta, start + delta + value.length);
        delta += diff;
      }
      if (parts.length) text = parts.join('') + text.slice(end);
      if (edits.length) passes.push(edits);
    });
    if (text !== source) result.push([index, text, passes]);
  });
  return result;
}

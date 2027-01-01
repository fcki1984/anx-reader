export interface DisplayRule {
  find: string;
  replacement: string;
  book: string | null;
  regex: boolean;
  translation: boolean;
  enabled?: boolean;
}

export type DisplayEdit = [number, string, number[][]];

// Charge retained offset maps and expansion, not ordinary same-size hits.
// Large chapters get a proportional budget. A runaway rule cannot consume
// the budget for later rules, or enlarge its own allowance by chaining edits.
export function replacementBudget(input: string[]) {
  const size = input.reduce((n, text) => n + text.length, 0);
  return { boundaries: Math.max(100000, size), growth: Math.max(2000000, size) };
}

export type ReplacementBudget = ReturnType<typeof replacementBudget>;

// Same sparse, UTF-16 boundary map as native replaceForDisplay. Foliate uses
// the passes in reverse to locate the original text for selections and notes.
export function replaceNodes(
  input: string[],
  rules: DisplayRule[],
  budget = replacementBudget(input),
  progress?: () => void,
): DisplayEdit[] {
  const result: DisplayEdit[] = [];
  let processed = 0;
  const patterns = rules.map(
    (r) => new RegExp(r.regex ? r.find : r.find.replace(/[.*+?^${}()|[\]\\]/g, '\\$&'), 'gmu'),
  );
  input.forEach((source, index) => {
    if (progress && ++processed % 2048 === 0) progress();
    let text = source;
    const passes: number[][] = [];
    rules.forEach((r, i) => {
      const edits: number[] = [];
      let delta = 0;
      const parts: string[] = [];
      let end = 0;
      for (const m of text.matchAll(patterns[i])) {
        if (progress && ++processed % 2048 === 0) progress();
        let space = budget.growth + m[0].length;
        const value = r.regex
          ? r.replacement.replace(/\$(\d+|\$)/g, (_, n: string) => {
              if (n === '$') return '$';
              if (+n >= m.length) throw Error('引用了不存在的捕获组');
              const capture = m[+n] ?? '';
              if ((space -= capture.length) < 0) throw Error('替换结果过大');
              return capture;
            })
          : r.replacement;
        const diff = value.length - m[0].length;
        if (diff > 0 && (budget.growth -= diff) < 0) throw Error('替换结果过大');
        if (diff && --budget.boundaries < 0) throw Error('替换后的原文定位信息过大');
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

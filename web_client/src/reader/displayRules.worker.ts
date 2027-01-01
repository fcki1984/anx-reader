import { replaceNodes, type DisplayEdit, type DisplayRule, type ReplacementBudget } from './replaceNodes';

type Job = { input: string[]; rules: DisplayRule[]; budget: ReplacementBudget };
export type RuleResult = { edits: DisplayEdit[]; budget: ReplacementBudget } | { error: string };

self.onmessage = ({ data }: MessageEvent<Job>) => {
  const { input, rules } = data;
  let budget = data.budget;
  let last = performance.now();
  const progress = () => {
    if (performance.now() - last < 100) return;
    self.postMessage(null);
    last = performance.now();
  };
  for (const rule of rules) {
    // Commit one complete rule at a time. If this worker must be killed, the
    // host can resume with the following rule and the last committed output.
    const next = { ...budget };
    try {
      const edits = replaceNodes(input, [rule], next, progress);
      for (const [i, text] of edits) input[i] = text;
      budget = next;
      self.postMessage({ edits, budget });
    } catch (e) {
      self.postMessage({ error: e instanceof SyntaxError ? '正则表达式无效'
        : e instanceof Error ? e.message : '执行失败' });
    }
  }
};

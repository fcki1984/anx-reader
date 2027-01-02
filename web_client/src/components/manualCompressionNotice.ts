import type { CompressionDecision } from '../api/compaction';

const known = (value: unknown): value is number => Number.isSafeInteger(value) && (value as number) >= 0;

function summaryUsage(usage: CompressionDecision['usage']) {
  if (!usage) return '';
  return (
    '输入 ' +
    (known(usage.inputTokens) ? usage.inputTokens : '未提供') +
    ' · 输出 ' +
    (known(usage.outputTokens) ? usage.outputTokens : '未提供') +
    ' · 缓存命中 ' +
    (known(usage.cacheReadTokens) ? usage.cacheReadTokens : '未提供')
  );
}

export function manualCompressionNotice(decision?: CompressionDecision) {
  const size =
    known(decision?.beforeTokens) && known(decision?.afterTokens)
      ? '整窗估算由 ' + decision.beforeTokens + ' 变为 ' + decision.afterTokens + ' tokens。'
      : '';
  const usage = summaryUsage(decision?.usage);
  return size + (usage ? '摘要用量（tokens） · ' + usage : '');
}

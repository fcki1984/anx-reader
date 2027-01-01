import { modelList, supportsTaskEffort, type modelTargets } from './optionalModels';
import type { AiProviderConfig } from './types';

export const defaultTemperature = 0.8;
export const defaultContext = 256000;

const protocolNames = {
  openai: 'Chat Completions',
  responses: 'Responses',
  anthropic: 'Anthropic',
  gemini: 'Gemini',
};

// Match the service's model ID checks. User-facing prefixes are never a
// capability signal. Unknown compatible gateways may accept both parameters.
const restrictedTemperature = /^(?:openai\/)?(?:o[1-9]\d*|gpt-5(?:\.\d+)?)(?:-|$)/i;
const validTokens = (n: number) => Number.isSafeInteger(n) && n >= 1;
const outputConflict = (output: number | null | undefined, window: number) =>
  output != null && validTokens(output) && validTokens(window) && output >= window;
const validTemperature = (n: number) => Number.isFinite(n) && n >= 0 && n <= 2;

function tokenIssue(label: string, value?: number | null) {
  if (value == null || validTokens(value)) return;
  if (value > Number.MAX_SAFE_INTEGER)
    return label + '过大，最多可精确保存 ' + Number.MAX_SAFE_INTEGER + '。';
  return label + '须留空或填写正整数。';
}

export function generationIssue(p: AiProviderConfig) {
  if (!validTemperature(p.temperature ?? defaultTemperature)) return '温度须在 0 到 2 之间。';
  const issue = tokenIssue('上下文上限', p.contextLimit) ?? tokenIssue('输出上限', p.maxTokens);
  if (issue) return issue;
  for (const model of modelList(p)) {
    const invalid = tokenIssue(model + ' 的上下文上限', p.modelContextLimits?.[model]);
    if (invalid) return invalid;
  }
}

// A provider can serve several models with different windows. A conflict
// belongs to this target, not to the catalog or to its other models.
export function modelParameters(provider: AiProviderConfig, model: string) {
  const id = model.trim();
  const protocol = provider.modelProtocols?.[id] ?? provider.protocol;
  const window = provider.modelContextLimits?.[id] ?? provider.contextLimit ?? defaultContext;
  const configured = provider.temperature ?? defaultTemperature;
  const temperature =
    (protocol === 'openai' || protocol === 'responses') && restrictedTemperature.test(id)
      ? undefined
      : protocol === 'anthropic'
        ? Math.min(configured, 1)
        : configured;
  const output = provider.maxTokens;

  return {
    protocol: protocolNames[protocol],
    window,
    effort: supportsTaskEffort(protocol, id),
    conflict: outputConflict(output, window),
    temperature: temperature === undefined ? '不发送温度' : '请求温度 ' + temperature,
    output:
      output != null
        ? '输出上限 ' + output
        : protocol === 'anthropic'
          ? '输出按可用窗口设置'
          : '输出由服务商决定',
  };
}

// Keep the selection and request identifiers intact. An incompatible target
// can still be selected while the reader is correcting its window.
export function outputWarnings(
  providers: AiProviderConfig[],
  choices: ReturnType<typeof modelTargets>,
  summaryLimit = 0,
) {
  const limits = new Map(providers.map((p) => [p.id, p.maxTokens]));
  const warnings = new Map<string, string>();
  for (const { id, providerId, limit } of choices) {
    const output = summaryLimit > 0 ? summaryLimit : limits.get(providerId);
    if (outputConflict(output, limit)) {
      const field = summaryLimit > 0 ? '摘要输出上限' : '供应商设置';
      warnings.set(id, '输出上限 ' + output + ' 须小于窗口 ' + limit + '，请调整' + field + '或更换模型。');
    }
  }
  return warnings;
}

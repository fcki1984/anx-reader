import type { AiChatMessage, GenerationSettings, RequestUsage } from '../api/types';

function cacheLabel({ inputTokens: input, cacheReadTokens: cached }: RequestUsage) {
  if (cached == null) return '缓存命中 未提供';
  const ratio = input && input >= cached ? '（' + ((100 * cached) / input).toFixed(1) + '%）' : '';
  const missing = input != null && input >= cached ? ' · 未命中 ' + (input - cached) + ' tokens' : '';
  return '缓存命中 ' + cached + ' tokens' + ratio + missing;
}

function Generation({ settings }: { settings?: GenerationSettings }) {
  if (!settings || !Number.isSafeInteger(settings.window) || settings.window <= 0) return null;
  const { temperature, reportedTemperature, maxOutputTokens, automatic } = settings;
  const protocol = { openai: 'Chat Completions', responses: 'Responses', anthropic: 'Messages', gemini: 'Gemini' }[settings.protocol];
  if (typeof protocol !== 'string' || (!automatic && !Number.isSafeInteger(maxOutputTokens))) return null;
  return (
    <div className="mt-1 grid gap-1">
      <span>{protocol} · 窗口 {settings.window} · 输出上限 {automatic ? '自动' : maxOutputTokens}
        {automatic && Number.isSafeInteger(maxOutputTokens) && '（本次发送 ' + maxOutputTokens + '）'}
      </span>
      <span>
        {settings.temperatureRejected ? '上游不支持温度，已省略后重试'
          : !Number.isFinite(temperature) ? '该模型未发送温度' : '请求温度 ' + temperature}
        {Number.isFinite(reportedTemperature) && ' · 上游回显 ' + reportedTemperature}
      </span>
      {settings.cacheKeyRejected ? <span>上游不支持缓存键，已省略后重试</span>
        : settings.cacheKeySent ? <span>已发送会话缓存键</span> : null}
    </div>
  );
}

export function ChatUsage({ model, usage }: Pick<AiChatMessage, 'model' | 'usage'>) {
  if (!model && !usage) return null;
  const requests = Array.isArray(usage?.requests) ? usage.requests.filter(Boolean) : [];
  const searchRequests = Array.isArray(usage?.searchRequests) ? usage.searchRequests.filter(Boolean) : [];
  const count = usage?.requestCount ?? requests.length;
  const single = count === 1 && requests.length === 1 ? { ...usage, ...requests[0] } : usage;
  const { inputTokens: input, outputTokens: output, cacheReadTokens: cached } = single ?? {};
  const complete =
    count > 1 &&
    requests.length === count &&
    requests.every(
      (call) =>
        call.inputTokens != null &&
        call.cacheReadTokens != null &&
        call.cacheReadTokens >= 0 &&
        call.inputTokens >= call.cacheReadTokens,
    );
  return (
    <details aria-label="模型用量" className="text-sm">
      <summary className="cursor-pointer rounded-lg px-3 py-2">用量</summary>
      <div className="grid gap-1 px-3 py-1 text-[var(--anx-on-surface-variant)]">
        {model && (
          <span>
            {searchRequests.length ? '主模型' : '模型'} · {model}
          </span>
        )}
        {count > 1 ? (
          <>
            <span>主模型本轮共 {count} 次请求</span>
            {input != null && <span>输入合计 {input} tokens</span>}
            {!complete && <span>本轮缓存命中 未提供完整计数</span>}
            {complete && (
              <span>
                本轮
                {cacheLabel({
                  inputTokens: requests.reduce((n, call) => n + (call.inputTokens ?? 0), 0),
                  cacheReadTokens: requests.reduce((n, call) => n + (call.cacheReadTokens ?? 0), 0),
                })}
              </span>
            )}
            {output != null && <span>输出合计 {output} tokens</span>}
            {requests.map((call) => (
              <div key={call.request} className="border-t border-[var(--anx-outline-variant)] py-1">
                <strong>{call.request === 1 ? '首次请求' : '第 ' + call.request + ' 次请求'}</strong>
                <div>
                  输入 {call.inputTokens ?? '未提供'} · 输出 {call.outputTokens ?? '未提供'}
                </div>
                <div>{cacheLabel(call)}</div>
                <Generation settings={call.generation} />
              </div>
            ))}
            {!requests.length && <span>分次用量未提供</span>}
          </>
        ) : input == null && output == null && cached == null ? (
          <span>服务未提供用量</span>
        ) : (
          <>
            {count === 1 && <span>主模型本轮共 1 次请求</span>}
            <span>输入 {input == null ? '未提供' : input + ' tokens'}</span>
            {output != null && <span>输出 {output} tokens</span>}
            <span>{cacheLabel(single ?? {})}</span>
          </>
        )}
        {count === 1 && <Generation settings={requests[0]?.generation} />}
        {searchRequests.map((call) => (
          <div className="border-t border-[var(--anx-outline-variant)] py-1" key={call.request}>
            <strong>
              {call.task === 'web' ? '联网搜索' : call.task === 'additional' ? '另选书籍检索' : '书内检索'}
              子代理 · {call.model}
            </strong>
            <div>
              输入 {call.inputTokens ?? '未提供'} · 输出 {call.outputTokens ?? '未提供'}
            </div>
            <div>{cacheLabel(call)}</div>
          </div>
        ))}
      </div>
    </details>
  );
}

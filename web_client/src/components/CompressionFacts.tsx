import type { CompressionDecision, CompressionReceipt } from '../api/compaction';
import type { AiChatMessage } from '../api/types';

const stages = { before: '提问前', after: '回答结束后', manual: '手动压缩' };
const actions = {
  prepared: '已准备摘要',
  applied: '已采用摘要',
  deferred: '稍后压缩',
  skipped: '未压缩',
  failed: '压缩未完成',
};
const reasons = {
  idle: '闲置后达到提前压缩线',
  trigger: '达到常规触发线',
  window: '达到窗口上限',
  below: '低于触发线',
  warm: '近期有缓存命中',
  no_history: '没有可压缩的完整旧问答',
  busy: '仍有压缩任务在运行',
  unavailable: '压缩模型不可用',
  unchanged: '没有可采用的更短摘要',
  manual: '手动请求',
  failed: '本次生成失败',
  model_length: '模型达到输出上限',
  partial: '仅压缩了部分较早的问答',
};
const known = (value: unknown): value is number => Number.isSafeInteger(value) && (value as number) >= 0;

export function summaryUsage(usage: CompressionDecision['usage']) {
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

function Source({
  throughId,
  messages,
  jump,
}: {
  throughId?: string;
  messages?: AiChatMessage[];
  jump?: (id: string) => void;
}) {
  if (!throughId || !messages || !jump) return null;
  const end = messages.findIndex((m) => m.id === throughId && m.role === 'assistant' && !m.internal);
  if (end < 0) return null;
  const questions = messages.slice(0, end).filter((m) => m.role === 'user' && !m.internal);
  const question = questions.at(-1);
  return question ? (
    <button
      type="button"
      className="min-h-8 font-medium text-[var(--anx-primary)]"
      onClick={() => jump(question.id)}
    >
      查看第 {questions.length} 轮原问题
    </button>
  ) : null;
}

function CompressionCalls({ usage }: { usage: CompressionDecision['usage'] }) {
  const calls = usage?.requests;
  if (!Array.isArray(calls) || calls.length < 2) return null;
  return (
    <details>
      <summary className="cursor-pointer">逐次用量</summary>
      {calls.map((call, index) => call && (
        <p key={index}>第 {index + 1} 次 · {summaryUsage(call)}</p>
      ))}
    </details>
  );
}

function Decision({ item }: { item: CompressionDecision }) {
  const before = known(item.beforeTokens);
  const after = known(item.afterTokens);
  const timing = known(item.idleMinutes) ? ' · 闲置 ' + item.idleMinutes + ' 分钟' : '';
  return (
    <>
      <p className="font-medium">
        {stages[item.stage]} · {actions[item.action]}
        {timing}
      </p>
      {Object.hasOwn(reasons, item.reason) && <p>{reasons[item.reason]}</p>}
      {(before || after) && (
        <p>
          整窗估算{before && <> · 压缩前 {item.beforeTokens}</>}
          {after && <> · 压缩后 {item.afterTokens}</>}
          {known(item.windowTokens) && <> / {item.windowTokens}</>} tokens
          {known(item.reservedTokens) && <>，含输出预留 {item.reservedTokens} tokens</>}
        </p>
      )}
      {(known(item.triggerTokens) || known(item.targetTokens)) && (
        <p>
          {known(item.triggerTokens) && <>触发线 {item.triggerTokens} tokens</>}
          {known(item.triggerTokens) && known(item.targetTokens) && ' · '}
          {known(item.targetTokens) && <>目标 {item.targetTokens} tokens</>}
        </p>
      )}
      {(known(item.inputTokens) || known(item.cacheReadTokens)) && (
        <p>
          {known(item.inputTokens) && <>参考请求输入 {item.inputTokens} tokens · </>}
          缓存命中 {known(item.cacheReadTokens) ? item.cacheReadTokens + ' tokens' : '未提供'}
        </p>
      )}
      {known(item.requests) && <p>摘要模型请求 {item.requests} 次</p>}
      {item.usage && <p>摘要用量（tokens） · {summaryUsage(item.usage)}</p>}
      <CompressionCalls usage={item.usage} />
    </>
  );
}

// Historical receipts are immutable. Never infer a hit from idle time,
// reuse a sibling's message ID, or assume a prepared summary was applied.
export function CompressionFacts({
  report,
  after,
  messages,
  jump,
  expanded = false,
}: {
  report?: CompressionReceipt;
  after?: CompressionReceipt;
  messages?: AiChatMessage[];
  jump?: (id: string) => void;
  expanded?: boolean;
}) {
  const tools = report?.toolCompaction;
  const handoff = report?.handoff;
  // Answer usage is immutable. A background receipt can arrive later,
  // even after a new question, so merge by its owning message only.
  const background = Array.isArray(after?.decisions)
    ? after.decisions.filter((item) => item?.stage === 'after' && Object.hasOwn(actions, item.action))
    : [];
  const decisions = [
    ...(Array.isArray(report?.decisions) ? report.decisions.filter(
      (item) => item && Object.hasOwn(stages, item.stage) && Object.hasOwn(actions, item.action) &&
        !(item.stage === 'after' && background.length),
    ) : []),
    ...background,
  ];
  const toolResult =
    tools &&
    known(tools.covered) &&
    known(tools.retained) &&
    (tools.covered > 0 ||
      (known(tools.requests) && tools.requests > 0) ||
      tools.failed ||
      tools.evidenceOutsideWindow);
  const transferred =
    handoff &&
    known(handoff.remaining) &&
    typeof handoff.used === 'boolean' &&
    (!messages || messages.some((m) => m.id === handoff.throughId && m.role === 'assistant' && !m.internal));
  if (!toolResult && !transferred && !decisions.length) return null;
  const body = (
    <div className="grid min-w-0 gap-2 text-sm leading-relaxed [overflow-wrap:anywhere]">
      {decisions.map((item, index) => (
        <section key={index}>
          <Decision item={item} />
          <Source throughId={item.throughId} messages={messages} jump={jump} />
        </section>
      ))}
      {!!toolResult && (
        <section>
          {tools.covered > 0 && (
            <p>
              本轮{tools.summarized == null ? '在本地归纳' : '精简'}了 {tools.covered} 个已完成的工具步骤
              {tools.retained > 0 && <>，保留了最近 {tools.retained} 步</>}。
            </p>
          )}
          {known(tools.requests) && (
            <p>
              本轮对话模型另请求 {tools.requests} 次
              {known(tools.summarized) && <>，摘要覆盖 {tools.summarized} 步</>}。
            </p>
          )}
          {known(tools.prefixRequests) && tools.prefixRequests > 0 && (
            <p>沿用主请求前缀 {tools.prefixRequests} 次，实际命中以服务商用量为准。</p>
          )}
          {!!tools.notShorter && known(tools.notShorter) && (
            <p>有 {tools.notShorter} 次摘要未缩短输入，当时保留了原文。</p>
          )}
          {tools.usage && <p>工具摘要用量（tokens） · {summaryUsage(tools.usage)}</p>}
          <CompressionCalls usage={tools.usage} />
          {tools.evidenceOutsideWindow ? (
            <p>
              {tools.failed && '工具摘要未全部完成。'}
              上下文空间不足，模型没有收到全部工具依据。可在本轮工具过程中核对完整结果。
            </p>
          ) : (
            tools.failed && (
              <p>
                工具摘要未全部完成。
                {known(tools.summarized) && tools.covered > tools.summarized ? (
                  <>其中 {tools.covered - tools.summarized} 步只保留了公开结果预览。</>
                ) : (
                  '未归纳的步骤仍使用原文。'
                )}
                可在原回答查看工具过程。
              </p>
            )
          )}
        </section>
      )}
      {transferred && (
        <section>
          <p>
            短期交接 · {handoff.used ? '本轮已使用' : '本轮未使用'}
            {handoff.remaining > 0 ? '，还可沿用 ' + handoff.remaining + ' 轮' : '，已到期'}。
            {handoff.partial && '只覆盖了部分工具结果。'}
          </p>
          <Source throughId={handoff.throughId} messages={messages} jump={jump} />
        </section>
      )}
    </div>
  );
  if (expanded) return body;
  if (
    !toolResult &&
    !transferred &&
    decisions.every((d) => d.reason === 'below' || d.reason === 'no_history')
  )
    return null;
  return (
    <details className="mt-1 text-sm">
      <summary className="cursor-pointer py-1">本轮上下文</summary>
      {body}
    </details>
  );
}

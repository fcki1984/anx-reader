import type { AiChatMessage, AiSession, CloudServicesConfig } from './types';
import type { CompressionModel, CompressionOptions } from './compaction';
import { summaryBoundary } from './context';
import { hasTaskDefault, modelTargets, taskDefault } from './optionalModels';

export function compressionTargets(config?: CloudServicesConfig) {
  return modelTargets(config?.ai.providers ?? []);
}

// A multi-step tool chain is billed across requests. Its sum is not the
// size of any one context window, even if the answer is very short.
export function firstRequestInput(usage?: AiChatMessage['usage']) {
  if (!usage) return;
  const first = Array.isArray(usage.requests)
    ? usage.requests.find((item) => item?.request === 1)?.inputTokens
    : undefined;
  return (
    usage.firstInputTokens ??
    first ??
    (usage.requestCount === 1 ? (usage.inputTokens ?? usage.lastInputTokens) : undefined)
  );
}

// Match the hub's chat scene and per-model overrides. The trigger uses the
// conversation window even when a separate model creates the summary.
export function compressionRoute(
  config: CloudServicesConfig | undefined,
  model: CompressionModel,
  settings: CompressionOptions,
) {
  const ai = config?.ai;
  const targets = compressionTargets(config);
  const route = model.providerId
    ? ai?.providers.find((p) => p.id === model.providerId)
    : ai?.scenes
      ? ai.scenes.chat
      : ai?.providers.find((p) => p.id === ai.activeProviderId);
  const conversation = targets.find(
    (t) => t.id === JSON.stringify([route?.id, (model.providerId && model.model) || route?.model]),
  );
  const followDefault =
    !settings.useConversation && (settings.route === 'default' || hasTaskDefault(config, 'compression'));
  const chosen = followDefault
    ? taskDefault(config, 'compression')
    : settings.route
      ? targets.find((t) => t.id === settings.route && (!settings.target || settings.target === t.target))
      : conversation;
  return {
    model: model.providerId && !conversation ? undefined : chosen?.label,
    ...(followDefault && { followDefault }),
    budget: conversation?.limit,
  };
}

// Mirrors estimateChatTokens and compactBranch. This estimates conversation
// text only. The reported input of the latest turn includes other material.
function tokens(text: string) {
  let units = 0;
  for (const c of text) units += c.length > 1 ? 6 : c.charCodeAt(0) < 128 ? 1 : 3;
  return Math.ceil(units / 3);
}
export function compressionSize(messages: AiChatMessage[], summary?: AiSession['contextSummary']) {
  const boundary = summaryBoundary(messages, summary);
  return messages
    .slice(boundary + 1)
    .reduce((n, m) => n + tokens(m.content) + 8, boundary < 0 ? 0 : tokens(summary!.text));
}

export function canCompress(messages: AiChatMessage[]) {
  let hasQuestion = false;
  let complete = false;
  for (const m of messages) {
    if (m.internal) continue;
    if (m.role === 'user') {
      if (complete) return true;
      hasQuestion = true;
    } else if (hasQuestion && m.role === 'assistant') {
      // Older transcripts can split one reply into several assistant rows.
      // Only the last one in that turn can be the saved summary boundary.
      complete = !m.interruption && !!m.content.trim();
    }
  }
  return complete;
}

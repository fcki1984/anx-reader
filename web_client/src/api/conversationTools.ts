import type { TurnOptions } from '../components/ReadingTools';
import type { CloudServicesConfig } from './types';
import { hasTaskDefault, modelTargets, taskDefault } from './optionalModels';

// Select and pin the destination before saving a question. Passing a default
// is never an instruction to enable a tool or to extract a memory.
export function conversationTools(options: TurnOptions, config?: CloudServicesConfig) {
  const { webSearch, webAgent, bookAgent, otherBookAgent, bookTrail, webTrail, ...local } = options;
  const agents = modelTargets(config?.ai.providers ?? []);
  const destination = (task: 'bookAgent' | 'webAgent', override?: string) =>
    override ? agents.find((m) => m.route === override) : taskDefault(config, task);
  const web = webSearch ? destination('webAgent', webAgent) : undefined;
  if (webSearch && webSearch !== config?.search?.baseUrl)
    return '联网搜索服务已变化，请关闭联网搜索后重新授权。';
  if (webSearch && !web)
    return webAgent
      ? '联网搜索子代理模型或地址已变化，请重新选择或关闭联网搜索。'
      : '请先选择联网搜索子代理模型，或关闭联网搜索后继续对话。';
  const needBook = options.searchBook && bookAgent !== 'direct';
  const book = needBook ? destination('bookAgent', bookAgent) : undefined;
  if (needBook && !book) return '书内检索子代理未配置或地址已变化，请重新选择或改为直接查原文。';
  const needExtra = options.otherBooks?.some((b) => b.passages) && otherBookAgent !== 'direct';
  const extra = needExtra ? destination('bookAgent', otherBookAgent) : undefined;
  if (needExtra && !extra) return '另选书籍的检索子代理未配置或地址已变化，请重新选择或改为直接查原文。';
  return {
    ...local,
    bookAgent: book?.id,
    bookTarget: book?.target,
    bookTrail: book && bookTrail,
    ...(book && !bookAgent && { bookDefault: true }),
    ...(extra && {
      otherBookAgent: extra.id,
      otherBookTarget: extra.target,
      ...(!otherBookAgent && { otherBookDefault: true }),
    }),
    ...(web && {
      webSearch,
      webAgent: web.id,
      webTarget: web.target,
      webTrail,
      ...(!webAgent && { webDefault: true }),
    }),
    ...(hasTaskDefault(config, 'memory') && {
      memoryDefaultRoute: taskDefault(config, 'memory')?.route ?? null,
    }),
    ...(hasTaskDefault(config, 'compression') && {
      compressionDefault: !!taskDefault(config, 'compression'),
    }),
  };
}

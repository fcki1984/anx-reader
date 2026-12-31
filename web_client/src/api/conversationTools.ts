import type { TurnOptions } from '../components/ReadingTools';
import type { CloudServicesConfig } from './types';
import { hasTaskDefault, taskDefault } from './optionalModels';
import { sameSearchTarget } from './searchEndpoint';

export type SearchScope = { bookKey?: string; scope?: string };

// A scope identifies books, never grants access to them. Pin the destination
// only after checking the effective permissions and the latest cloud config.
export function conversationTools(
  options: TurnOptions,
  config?: CloudServicesConfig,
  { bookKey, scope }: SearchScope = {},
) {
  const { webSearch, bookTrail, webTrail, otherBooks, ...local } = options;
  const library = scope === 'library';
  const selected = library ? [] : (otherBooks?.filter((b) => b.bookKey !== bookKey) ?? []);
  const inRange = !!bookKey || library || selected.length > 0;
  const searchBook = inRange && !!options.searchBook;
  const searchNotes = inRange && !!options.searchNotes;
  const webEnabled = webSearch !== undefined;
  if (webEnabled && !config?.search?.baseUrl) return '尚未配置联网搜索服务，请前往设置或关闭本对话联网。';
  if (webEnabled && !sameSearchTarget(webSearch, config?.search?.baseUrl))
    return '联网搜索服务地址已变化，请关闭联网搜索后重新授权。';
  const web = webEnabled ? taskDefault(config, 'webAgent') : undefined;
  if (webEnabled && config?.ai?.taskDefaults?.webAgent && !web)
    return '指定的联网搜索子代理不可用，请在设置中重新选择或改用主模型直接查。';
  if (searchBook && !config?.ai) return '无法核对书内搜索执行方式，请重新连接云库后重试。';
  const book = searchBook ? taskDefault(config, 'bookAgent') : undefined;
  if (searchBook && config?.ai?.taskDefaults?.bookAgent && !book)
    return '指定的书内搜索子代理不可用，请在设置中重新选择或改用主模型直接查。';
  return {
    ...local,
    searchBook,
    searchNotes,
    ...(book && {
      bookAgent: book.id,
      bookTarget: book.target,
      bookDefault: true,
      bookTrail,
    }),
    ...(selected.length > 0 &&
      (searchBook || searchNotes) && {
        otherBooks: selected.map(({ bookKey, fileSha256 }) => ({ bookKey, fileSha256 })),
      }),
    ...(webEnabled && { webSearch }),
    ...(web && { webAgent: web.id, webTarget: web.target, webTrail, webDefault: true }),
    ...(hasTaskDefault(config, 'memory') && {
      memoryDefaultRoute: taskDefault(config, 'memory')?.route ?? null,
    }),
    ...(hasTaskDefault(config, 'compression') && {
      compressionDefault: !!taskDefault(config, 'compression'),
    }),
  };
}

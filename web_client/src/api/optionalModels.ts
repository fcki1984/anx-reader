import type { AiProviderConfig, CloudServicesConfig, OptionalTask } from './types';

// Keep only the public fields needed by the selector and the pinned request.
// In particular, do not persist a provider, its credentials or a query string.
function usableProvider(provider: AiProviderConfig) {
  if (!provider.id || provider.enabled === false || provider.available === false) return false;
  const url = provider.baseUrl;
  if (!url || !/^https?:\/\//i.test(url) || /[\s\\?#]/.test(url)) return false;
  try {
    const { username, password, port } = new URL(url);
    return !username && !password && port !== '0';
  } catch {
    return false;
  }
}

export function modelTargets(providers: AiProviderConfig[]) {
  return providers.filter(usableProvider).flatMap((p) =>
    [...new Set([p.model, ...(p.models ?? [])])]
      .filter((model) => model?.trim())
      .map((model) => {
        const protocol = p.modelProtocols?.[model] ?? p.protocol;
        return {
          label: p.name + ' · ' + model,
          id: JSON.stringify([p.id, model]),
          target: JSON.stringify([p.baseUrl, protocol]),
          route: JSON.stringify([p.id, model, p.baseUrl, protocol]),
          limit: p.modelContextLimits?.[model] ?? p.contextLimit ?? 256000,
        };
      }),
  );
}

// These are shortcuts in the existing selectors, never effective defaults.
// Save the chosen destination at selection time, not a reference to a later
// cloud setting. A previously selected device route stays ahead of the hint.
export function optionalChoices(
  config: CloudServicesConfig | undefined,
  task: OptionalTask,
  recent?: string,
) {
  const preferred = config?.ai?.optionalModels?.[task];
  const id = preferred && JSON.stringify([preferred.id, preferred.model]);
  const effort = task === 'bookAgent' || task === 'webAgent' ? undefined : preferred?.effort;
  return modelTargets(config?.ai?.providers ?? [])
    .map((model) => {
      const cloud = model.id === id;
      const previous = model.route === recent;
      return {
        ...model,
        label: (cloud ? '云端选择 · ' : '') + model.label + (previous ? '（上次选择）' : ''),
        effort: cloud && effort && ['auto', 'low', 'medium', 'high'].includes(effort) ? effort : undefined,
        priority: previous ? 2 : cloud ? 1 : 0,
      };
    })
    .sort((a, b) => b.priority - a.priority);
}

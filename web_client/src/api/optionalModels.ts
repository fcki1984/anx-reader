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

// A provider is useful only when the same model name is available from
// more than one place. Equal display names still need a distinct identifier.
export function describeModels(providers: AiProviderConfig[]) {
  const names = new Map<string, Set<string>>();
  const ids = new Map<string, Set<string>>();
  for (const p of providers) {
    for (const model of [p.model, ...(p.models ?? [])]) {
      if (!model?.trim()) continue;
      if (!names.has(model)) names.set(model, new Set());
      names.get(model)!.add(p.id);
      const key = JSON.stringify([p.name, model]);
      if (!ids.has(key)) ids.set(key, new Set());
      ids.get(key)!.add(p.id);
    }
  }
  return (provider: AiProviderConfig, model: string) => {
    if ((names.get(model)?.size ?? 0) <= 1) return model;
    const duplicate = (ids.get(JSON.stringify([provider.name, model]))?.size ?? 0) > 1;
    return (
      (duplicate ? provider.name + ' (' + provider.id + ')' : provider.name || provider.id) + ' · ' + model
    );
  };
}

export function modelTargets(providers: AiProviderConfig[]) {
  const available = providers.filter(usableProvider);
  const describe = describeModels(available);
  return available.flatMap((p) =>
    [...new Set([p.model, ...(p.models ?? [])])]
      .filter((model) => model?.trim())
      .map((model) => {
        const protocol = p.modelProtocols?.[model] ?? p.protocol;
        return {
          label: describe(p, model),
          id: JSON.stringify([p.id, model]),
          target: JSON.stringify([p.baseUrl, protocol]),
          route: JSON.stringify([p.id, model, p.baseUrl, protocol]),
          limit: p.modelContextLimits?.[model] ?? p.contextLimit ?? 256000,
        };
      }),
  );
}

// Keep in step with anx_sync_core/model_generation.dart. Model-specific
// protocol overrides take precedence over the gateway's default protocol.
export function supportsTaskEffort(protocol: string | undefined, model: string) {
  return (
    (protocol === 'openai' || protocol === 'responses') &&
    !!model.trim() &&
    !/^(?:openai\/)?(?:gpt-3\.5|gpt-4(?:o|\.1|\.5)?|text-embedding|o1-(?:mini|preview))(?:-|$)/i.test(
      model.trim(),
    )
  );
}

export function hasTaskDefault(config: CloudServicesConfig | undefined, task: OptionalTask) {
  // A null entry means the cloud default has been explicitly turned off.
  return Object.hasOwn(config?.ai?.taskDefaults ?? {}, task);
}

export function optionalChoices(config: CloudServicesConfig | undefined, task: OptionalTask) {
  const preferred = config?.ai?.taskDefaults?.[task];
  const id = preferred && JSON.stringify([preferred.id, preferred.model]);
  return modelTargets(config?.ai?.providers ?? []).map((model) => {
    const current = preferred && model.id === id;
    const effort =
      current && supportsTaskEffort(JSON.parse(model.target)[1], preferred.model)
        ? preferred.effort
        : undefined;
    return {
      ...model,
      isDefault: !!current,
      effort: effort && ['low', 'medium', 'high'].includes(effort) ? effort : 'auto',
    };
  });
}

export function taskDefault(config: CloudServicesConfig | undefined, task: OptionalTask) {
  return optionalChoices(config, task).find((model) => model.isDefault);
}

export function defaultLabel(config: CloudServicesConfig | undefined, task: OptionalTask) {
  const model = taskDefault(config, task);
  return (
    model?.label ??
    (config?.ai?.taskDefaults?.[task] ? '模型不可用' : hasTaskDefault(config, task) ? '已停用' : '未配置')
  );
}

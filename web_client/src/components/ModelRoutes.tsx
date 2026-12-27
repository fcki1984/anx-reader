import type { AiProviderConfig, CloudServicesConfig } from '../api/types';

const scenes = { chat: '对话', inline: '想法', translate: '翻译', ocr: '文字识别', title: '会话标题' };
type Scene = keyof typeof scenes;
type Choice = { id: string; model: string };
export type Routes = Partial<Record<Scene, Choice | null>>;
export type Efforts = Partial<Record<Scene, string>>;
export function modelList(p: AiProviderConfig) {
  return [...new Set([p.model, ...(p.models ?? [])].map((m) => m.trim()).filter(Boolean))];
}

// Defaults and individual routes can refer to the same provider. A null
// draft route explicitly follows the default, superseding a saved override.
export function dependentUses(id: string, active: string, routes: Routes, local: Record<string, string>) {
  const uses = (Object.keys(scenes) as Scene[])
    .filter((name) => (routes[name]?.id ?? active) === id)
    .map((name) => scenes[name]);
  for (const [label, route] of Object.entries(local)) {
    if (!route) continue;
    try {
      const pair = JSON.parse(route);
      if (Array.isArray(pair) && pair[0] === id) uses.push(label);
    } catch {
      /* An unreadable browser preference is already inactive. */
    }
  }
  return uses;
}

export function ModelRoutes({
  providers,
  active,
  initial,
  routes,
  efforts,
  onRoutes,
  onEfforts,
}: {
  providers: AiProviderConfig[];
  active: string;
  initial: CloudServicesConfig['ai'];
  routes: Routes;
  efforts: Efforts;
  onRoutes: (routes: Routes) => void;
  onEfforts: (efforts: Efforts) => void;
}) {
  const options = providers
    .filter((p) => p.enabled !== false)
    .flatMap((p) => modelList(p).map((model) => ({ id: p.id, model })));
  const selected = providers.find((p) => p.id === active && p.enabled !== false);
  const describe = (c: Choice) => (providers.find((p) => p.id === c.id)?.name ?? c.id) + ' · ' + c.model;
  const defaultLabel = selected ? selected.name + ' · ' + selected.model : '待配置';
  return (
    <section className="mt-4 space-y-3">
      <h3 className="font-semibold">按用途选择模型</h3>
      <p className="text-sm">
        选定的模型不可用时会暂停请求。推理强度仅对支持该参数的 OpenAI 兼容模型生效。修改后请保存 AI 配置。
      </p>
      {(Object.keys(scenes) as Scene[]).map((scene) => {
        const choice = Object.hasOwn(routes, scene) ? routes[scene] : initial.routes?.[scene];
        const index = choice ? options.findIndex((o) => o.id === choice.id && o.model === choice.model) : -1;
        const label = scenes[scene];
        const destination = initial.scenes?.[scene];
        return (
          <div key={scene} className="grid gap-2 text-sm sm:grid-cols-[1fr_8rem]">
            <label>
              {label} · 已保存的去向 {destination ? describe(destination) : '待配置'}
              <select
                className="anx-field"
                aria-label={label + '模型'}
                value={choice ? String(index) : ''}
                onChange={(e) =>
                  onRoutes({
                    ...routes,
                    [scene]: e.target.value === '' ? null : options[Number(e.target.value)],
                  })
                }
              >
                <option value="">跟随默认 · {defaultLabel}</option>
                {choice && index < 0 && (
                  <option value="-1" disabled>
                    不可用 · {describe(choice)}
                  </option>
                )}
                {options.map((option, i) => (
                  <option value={i} key={i}>
                    {describe(option)}
                  </option>
                ))}
              </select>
            </label>
            <label>
              推理强度
              <select
                aria-label={label + '推理强度'}
                className="anx-field"
                value={efforts[scene] ?? initial.efforts?.[scene] ?? ''}
                onChange={(e) => onEfforts({ ...efforts, [scene]: e.target.value })}
              >
                <option value="">自动</option>
                <option value="low">低</option>
                <option value="medium">中</option>
                <option value="high">高</option>
              </select>
            </label>
          </div>
        );
      })}
    </section>
  );
}

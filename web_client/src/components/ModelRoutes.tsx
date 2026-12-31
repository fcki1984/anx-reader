import type { AiProviderConfig, CloudServicesConfig, OptionalModels, OptionalTask } from '../api/types';

import { ResolvedSelect } from './ResolvedSelect';
import { describeModels, supportsTaskEffort } from '../api/optionalModels';

const scenes = { chat: '对话', inline: '想法', translate: '翻译', ocr: '文字识别', title: '会话标题' };
const optionalLabels: Record<OptionalTask, string> = {
  bookAgent: '书内搜索',
  webAgent: '联网搜索',
  followUp: '智能追问',
  memory: '自动记忆',
  compression: '会话压缩',
};
type Scene = keyof typeof scenes;
type Choice = { id: string; model: string };
export type Routes = Partial<Record<Scene, Choice | null>>;
export type Efforts = Partial<Record<Scene, string>>;
export function modelList(p: AiProviderConfig) {
  return [...new Set([p.model, ...(p.models ?? [])].map((m) => m.trim()).filter(Boolean))];
}

// Defaults and individual routes can refer to the same provider. A null
// draft route explicitly follows the default, superseding a saved override.
export function dependentUses(
  id: string,
  active: string,
  routes: Routes,
  local: Record<string, string>,
  optional: OptionalModels = {},
) {
  const uses = (Object.keys(scenes) as Scene[])
    .filter((name) => (routes[name]?.id ?? active) === id)
    .map((name) => scenes[name]);
  const managed = (Object.keys(optional) as OptionalTask[]).map((task) => optionalLabels[task]);
  for (const [label, route] of Object.entries(local)) {
    if (!route || managed.includes(label)) continue;
    try {
      const pair = JSON.parse(route);
      if (Array.isArray(pair) && pair[0] === id) uses.push(label);
    } catch {
      /* An unreadable browser preference is already inactive. */
    }
  }
  for (const task of Object.keys(optionalLabels) as OptionalTask[]) {
    if (optional[task]?.id === id) uses.push(optionalLabels[task]);
  }
  return uses;
}

// Preserve an explicit stop when its provider or model has been removed.
// Otherwise a previous local selection might become active again.
export function remainingModels(choices: OptionalModels, providers: AiProviderConfig[]): OptionalModels {
  return Object.fromEntries(
    Object.entries(choices).map(([task, choice]) => [
      task,
      choice && providers.some((p) => p.id === choice.id && modelList(p).includes(choice.model))
        ? choice
        : null,
    ]),
  );
}

export function ModelRoutes({
  providers,
  active,
  initial,
  routes,
  efforts,
  onRoutes,
  onEfforts,
  optional,
  onOptional,
  onlyTask,
}: {
  onlyTask?: OptionalTask;
  providers: AiProviderConfig[];
  active: string;
  initial: CloudServicesConfig['ai'];
  routes: Routes;
  efforts: Efforts;
  onRoutes: (routes: Routes) => void;
  onEfforts: (efforts: Efforts) => void;
  optional: OptionalModels;
  onOptional: (choices: OptionalModels) => void;
}) {
  const available = providers.filter((p) => p.enabled !== false && p.available !== false);
  const labelFor = describeModels(available);
  const options = available.flatMap((p) => modelList(p).map((model) => ({ id: p.id, model })));
  const selected = available.find((p) => p.id === active && p.model?.trim());
  const describe = (c: Choice) => {
    const provider = available.find((p) => p.id === c.id);
    return provider ? labelFor(provider, c.model) : c.id + ' · ' + c.model;
  };
  const defaultLabel = selected ? labelFor(selected, selected.model) : '未配置';
  return (
    <section className="mt-4 space-y-3">
      <p className="text-sm">
        选定的模型不可用时会暂停请求。推理强度仅对支持该参数的 OpenAI 兼容模型生效。修改后请保存 AI 配置。
      </p>
      {!onlyTask &&
        (Object.keys(scenes) as Scene[]).map((scene) => {
          const choice = Object.hasOwn(routes, scene) ? routes[scene] : initial.routes?.[scene];
          const index = choice
            ? options.findIndex((o) => o.id === choice.id && o.model === choice.model)
            : -1;
          const label = scenes[scene];
          return (
            <div key={scene} className="grid gap-2 text-sm sm:grid-cols-[1fr_8rem]">
              <label>
                {label}
                <ResolvedSelect
                  display={choice ? (index < 0 ? '不可用 · ' : '') + describe(choice) : defaultLabel}
                  className="mt-1 min-h-12"
                  data-model-scene={scene}
                  aria-label={label + '模型'}
                  value={choice ? String(index) : ''}
                  onChange={(e) =>
                    onRoutes({
                      ...routes,
                      [scene]: e.target.value === '' ? null : options[Number(e.target.value)],
                    })
                  }
                >
                  <option value="">跟随默认{!selected && '（未配置）'}</option>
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
                </ResolvedSelect>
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
      <div className="space-y-3 text-sm">
        <p>同一云库的对话共用这些设置。保存模型不会开启工具或后台任务。</p>
        {(onlyTask ? [onlyTask] : (Object.keys(optionalLabels) as OptionalTask[])).map((task) => {
          const choice = optional[task];
          const index = options.findIndex((o) => o.id === choice?.id && o.model === choice?.model);
          const search = task === 'bookAgent' || task === 'webAgent';
          const label = optionalLabels[task];
          const provider = providers.find((p) => p.id === choice?.id);
          const protocol = choice && (provider?.modelProtocols?.[choice.model] ?? provider?.protocol);
          const adjustable = choice && supportsTaskEffort(protocol ?? undefined, choice.model);
          return (
            <div key={task} className="grid gap-2 sm:grid-cols-[1fr_8rem]">
              <label className="min-w-0">
                {label}
                {search && '执行方式'}
                <select
                  aria-label={label + (search ? '执行方式' : '默认模型')}
                  className="anx-field"
                  value={
                    choice ? String(index) : search || Object.hasOwn(optional, task) ? '' : 'unconfigured'
                  }
                  onChange={(e) => {
                    const next = { ...optional };
                    if (e.target.value === '') next[task] = null;
                    else next[task] = options[Number(e.target.value)];
                    onOptional(next);
                  }}
                >
                  {!search && !Object.hasOwn(optional, task) && (
                    <option value="unconfigured" disabled>
                      未配置
                    </option>
                  )}
                  <option value="">{search ? '主模型直接查' : '停用默认模型'}</option>
                  {choice && index < 0 && (
                    <option value="-1" disabled>
                      不可用 · {describe(choice)}
                    </option>
                  )}
                  {options.map((option, i) => (
                    <option value={i} key={i}>
                      {search && '指定子代理 · '}
                      {describe(option)}
                    </option>
                  ))}
                </select>
                {search && choice && index < 0 && (
                  <small role="alert">指定的子代理不可用，请重新选择或改用主模型直接查。</small>
                )}
              </label>
              {choice && index >= 0 && adjustable && (
                <label>
                  推理强度
                  <select
                    className="anx-field"
                    aria-label={label + '推理强度'}
                    value={choice.effort ?? ''}
                    onChange={(e) =>
                      onOptional({ ...optional, [task]: { ...choice, effort: e.target.value } })
                    }
                  >
                    <option value="">自动</option>
                    <option value="low">低</option>
                    <option value="medium">中</option>
                    <option value="high">高</option>
                  </select>
                </label>
              )}
            </div>
          );
        })}
      </div>
    </section>
  );
}

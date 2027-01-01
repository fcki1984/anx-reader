import { useSyncExternalStore } from 'react';
import type { AiProviderConfig, CloudServicesConfig, OptionalModels, OptionalTask } from '../api/types';

import { ResolvedSelect } from './ResolvedSelect';
import { ModelOptions } from './ModelOptions';
import { modelParameters, outputWarnings } from '../api/modelParameters';
import { compressionOptions, watchCompression } from '../api/compaction';
import { modelList, modelTargets, modelLabel } from '../api/optionalModels';

const scenes = { chat: '新会话默认', inline: '想法', translate: '翻译', ocr: '文字识别', title: '会话标题' };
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

function RouteParameters({
  provider,
  model,
  label,
  scene,
  summaryLimit = 0,
  effort,
  onEffort,
}: {
  provider: AiProviderConfig;
  model: string;
  label: string;
  scene?: Scene;
  summaryLimit?: number;
  effort?: string;
  onEffort: (value: string) => void;
}) {
  const values = modelParameters(
    summaryLimit > 0 ? { ...provider, maxTokens: summaryLimit } : provider,
    model,
  );
  const translated = scene === 'translate' && modelParameters({ ...provider, temperature: 0.1 }, model);
  const sampling =
    translated && translated.temperature !== values.temperature
      ? '翻译' + translated.temperature + ' · 解释' + values.temperature
      : values.temperature;
  return (
    <>
      {values.effort && (
        <label>
          推理强度
          <select
            aria-label={label + '推理强度'}
            className="anx-field"
            value={effort === 'auto' ? '' : (effort ?? '')}
            onChange={(event) => onEffort(event.target.value)}
          >
            <option value="">自动</option>
            <option value="low">低</option>
            <option value="medium">中</option>
            <option value="high">高</option>
          </select>
        </label>
      )}
      <p className="text-xs leading-relaxed text-[var(--anx-on-surface-variant)] sm:col-span-2">
        {values.protocol} · 窗口 {values.window} · {sampling} · {summaryLimit > 0 && '摘要'}
        {values.output}
        {!values.effort && ' · 此模型不支持设置推理强度'}
        {values.conflict && (
          <span role="alert" className="block text-[var(--anx-error)]">
            输出上限须小于模型窗口，请调整{summaryLimit > 0 ? '摘要输出上限' : '供应商设置'}或更换模型。
          </span>
        )}
      </p>
    </>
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
  const choices = modelTargets(providers);
  const warnings = outputWarnings(providers, choices);
  const summaryLimit = useSyncExternalStore(watchCompression, () => compressionOptions().output);
  const summaryWarnings = summaryLimit > 0 ? outputWarnings(providers, choices, summaryLimit) : warnings;
  const options = choices.map(({ providerId: id, model }) => ({ id, model }));
  const legacy = providers.find((p) => p.id === active);
  const describe = (c: Choice) => {
    const provider = providers.find((p) => p.id === c.id);
    return provider ? modelLabel(provider, c.model) : c.model;
  };
  return (
    <section className="mt-4 space-y-3">
      <p className="text-sm">
        {!onlyTask && '默认模型只用于新会话。'}
        推理强度选“自动”时不发送该参数。兼容服务以实际响应为准。修改后请保存 AI 配置。
      </p>
      {!onlyTask &&
        (Object.keys(scenes) as Scene[]).map((scene) => {
          const choice = Object.hasOwn(routes, scene)
            ? routes[scene]
            : (initial.routes?.[scene] ?? (initial.scenes ? initial.scenes[scene] : legacy));
          const index = choice
            ? options.findIndex((o) => o.id === choice.id && o.model === choice.model)
            : -1;
          const label = scenes[scene];
          const provider = providers.find((p) => p.id === choice?.id);
          return (
            <div key={scene} className="grid gap-2 text-sm sm:grid-cols-[minmax(0,1fr)_8rem]">
              <label className="min-w-0">
                {label}模型
                <ResolvedSelect
                  display={choice ? (index < 0 ? '不可用 · ' : '') + describe(choice) : '未配置'}
                  className="mt-1 min-h-12"
                  data-model-scene={scene}
                  aria-label={label + '模型'}
                  value={String(index)}
                  onChange={(e) =>
                    onRoutes({
                      ...routes,
                      [scene]: options[Number(e.target.value)],
                    })
                  }
                >
                  {!choice && (
                    <option value="-1" disabled>
                      未配置
                    </option>
                  )}
                  {choice && index < 0 && (
                    <option value="-1" disabled>
                      不可用 · {describe(choice)}
                    </option>
                  )}
                  <ModelOptions choices={choices} warnings={warnings} indexed />
                </ResolvedSelect>
              </label>
              {choice && index >= 0 && provider && (
                <RouteParameters
                  provider={provider}
                  model={choice.model}
                  scene={scene}
                  label={scene === 'chat' ? '对话' : label}
                  effort={efforts[scene] ?? initial.efforts?.[scene]}
                  onEffort={(value) => onEfforts({ ...efforts, [scene]: value })}
                />
              )}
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
          return (
            <div key={task} className="grid gap-2 sm:grid-cols-[minmax(0,1fr)_8rem]">
              <label className="min-w-0">
                {label}
                {search && '执行方式（选模型即指定子代理）'}
                <ResolvedSelect
                  display={
                    choice
                      ? (index < 0 ? '不可用 · ' : '') + describe(choice)
                      : search
                        ? '主模型直接查'
                        : Object.hasOwn(optional, task)
                          ? '停用默认模型'
                          : '未配置'
                  }
                  aria-label={label + (search ? '执行方式' : '默认模型')}
                  className="mt-1 min-h-12"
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
                  <ModelOptions
                    choices={choices}
                    warnings={task === 'compression' ? summaryWarnings : warnings}
                    indexed
                  />
                </ResolvedSelect>
                {search && choice && index < 0 && (
                  <small role="alert">指定的子代理不可用，请重新选择或改用主模型直接查。</small>
                )}
              </label>
              {choice && index >= 0 && provider && (
                <RouteParameters
                  provider={provider}
                  model={choice.model}
                  summaryLimit={task === 'compression' ? summaryLimit : 0}
                  label={label}
                  effort={choice.effort}
                  onEffort={(effort) => onOptional({ ...optional, [task]: { ...choice, effort } })}
                />
              )}
            </div>
          );
        })}
      </div>
    </section>
  );
}

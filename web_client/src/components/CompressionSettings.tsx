import { useState, useSyncExternalStore } from 'react';
import { cloudState } from '../api/cloudState';
import { useAiSettings } from './useAiSettings';
import type { AiChatMessage } from '../api/types';
import { useQuery } from '@tanstack/react-query';
import { api } from '../api/client';
import {
  compressionDefaults,
  compressionOptions,
  compressionKey,
  recalledTurns,
  saveCompression,
  watchCompression,
  compressionVersion,
  type CompressionOptions,
} from '../api/compaction';
import { hasTaskDefault, optionalChoices, taskDefault } from '../api/optionalModels';

const fields = [
  ['trigger', '常规触发占用（%）', 0],
  ['release', '压缩后目标（%）', 0],
  ['recent', '尽量保留最近轮数', 0],
  ['toolRecent', '优先保留最近工具步数', 1],
  ['handoffTurns', '工具线索交接轮数', 0],
  ['coldAfter', '闲置时间（分钟）', 0],
  ['coldTrigger', '闲置后触发占用（%）', 0],
  ['batch', '每批次轮数', 0],
  ['material', '每批材料上限（字符）', 0],
  ['output', '摘要输出上限（tokens）', 0],
  ['concurrency', '同时后台压缩的会话数', 1],
  ['retries', '缩小批次重试次数', 0],
  ['timeout', '单次等待（秒）', 1],
] as const;
const percent = (key: string) => key === 'trigger' || key === 'release' || key === 'coldTrigger';
const automatic = (key: string) => key === 'batch' || key === 'material' || key === 'output';
export function CompressionGuide({ settings }: { settings: CompressionOptions }) {
  const { trigger, release, recent, coldAfter = 30, coldTrigger = 45 } = settings;
  const cold = coldAfter > 0 && release < coldTrigger && coldTrigger < trigger;
  const handoff = settings.handoffTurns ?? recent;
  return (
    <div className="space-y-1 text-sm leading-relaxed text-[var(--anx-on-surface-variant)]">
      <p>
        只改变发给模型的内容，全部问答仍可查看。
        {recent === 0 ? (
          '可压缩全部已完成的问答。'
        ) : (
          <>尽量保留最近 {Number.isFinite(recent) ? recent : '…'} 轮原文。超出窗口时可能保留更少。</>
        )}
      </p>
      <ul className="list-disc space-y-1 pl-5">
        <li>
          <strong>工具执行中</strong>，上下文占用达到常规阈值（{Number.isFinite(trigger) ? trigger : '…'}
          %）时可归纳已完成的步骤，优先保留最近的结果。
        </li>
        <li>
          <strong>回答结束后</strong>，云库可在后台准备摘要，供当前分支的下一问使用。
        </li>
        <li>
          <strong>{coldAfter > 0 ? `闲置 ${coldAfter} 分钟后续聊` : '继续对话时'}</strong>，
          {cold ? `占用达到 ${coldTrigger}% 就先生成摘要，再回答新问题。` : '仍按常规阈值生成摘要。'}
          {!cold && coldAfter > 0 && `只有 ${coldTrigger}% 高于压缩后目标且低于常规阈值时，才会提前压缩。`}
        </li>
      </ul>
      <p>闲置时间用于决定何时准备摘要，缓存命中以服务商返回的用量为准。</p>
      <p>
        轮间摘要只发送对话文字，不发送原图或工具过程。轮内归纳只使用当前对话模型，可能额外调用并产生费用。
      </p>
      <p>
        {handoff === 0 ? (
          '已停用跨轮工具交接。'
        ) : (
          <>
            同一分支的工具线索最多沿用 {Number.isFinite(handoff) ? handoff : '…'}{' '}
            轮，仅提供给对话模型，不加入长期记忆。
          </>
        )}
      </p>
    </div>
  );
}

export function CompressionSettings({
  embedded = false,
  expanded = false,
}: { embedded?: boolean; expanded?: boolean } = {}) {
  const { values, set, merge, saved } = useAiSettings(compressionKey(), compressionOptions);
  const [notice, report] = useState('');
  const services = useQuery({ queryKey: ['servicesConfig'], queryFn: () => api.getServicesConfig() });
  const targets = optionalChoices(services.data, 'compression');
  const shared = hasTaskDefault(services.data, 'compression') || values.route === 'default';
  const follow = shared && !values.useConversation;
  const current = follow
    ? taskDefault(services.data, 'compression')
    : targets.find((t) => t.id === values.route);
  const unavailable = follow
    ? !current
    : !!values.route && (!current || (!!values.target && current.target !== values.target));
  return (
    <section className="anx-panel p-4">
      <details open={expanded || undefined}>
        <summary className="cursor-pointer font-semibold">
          {embedded ? '本书库的压缩设置' : '会话压缩'}
        </summary>
        <form
          className="mt-3 grid min-w-0 gap-3 text-sm"
          onChange={() => report('')}
          onSubmit={async (e) => {
            e.preventDefault();
            e.stopPropagation();
            if (values.enabled && unavailable) {
              report('原模型或地址已变化，请重新选择。');
              return;
            }
            try {
              const next = merge(
                follow
                  ? { ...values, route: 'default', effort: 'auto', target: '' }
                  : { ...values, target: unavailable ? values.target : (current?.target ?? '') },
              );
              if (!(next.release > 0 && next.release < next.trigger && next.trigger <= 100)) {
                report('压缩后目标应大于 0，且低于常规触发占用。');
                return;
              }
              for (const [key, label, min] of fields) {
                const value = next[key];
                if (key === 'handoffTurns' && value === undefined) continue;
                if (
                  value === undefined ||
                  !Number.isFinite(value) ||
                  value < min ||
                  (percent(key) ? value > 100 : !Number.isSafeInteger(value))
                ) {
                  report('请核对' + label + '。');
                  return;
                }
              }
              saveCompression(next);
              saved();
              await cloudState.flush();
              report('已保存');
            } catch {
              report('未能将设置保存到云库。');
            }
          }}
        >
          <label className="flex items-center gap-2">
            <input
              type="checkbox"
              checked={values.enabled}
              onChange={(e) => set({ ...values, enabled: e.target.checked })}
            />
            自动压缩长对话
          </label>
          <p>
            开启后由云库按会话窗口决定何时压缩，可能额外调用模型并产生费用。可以在会话菜单查看摘要、暂停或恢复原文。
          </p>
          <label className="flex items-center gap-2">
            <input
              type="checkbox"
              checked={values.recall}
              onChange={(e) => set({ ...values, recall: e.target.checked })}
            />
            按关键词回忆已压缩的对话
          </label>
          <small>
            按剩余空间补入当前分支里匹配的原问和原答，不另行调用模型。已保存的摘要在关闭自动压缩后仍可使用。
          </small>
          <label className="grid min-w-0 gap-1">
            压缩模型
            <select
              className="min-w-0 rounded-lg border p-2"
              value={follow ? 'default' : values.route}
              onChange={(e) =>
                set({
                  ...values,
                  route: e.target.value,
                  useConversation: e.target.value === '',
                  target: '',
                  effort: 'auto',
                })
              }
            >
              <option value="default" disabled={!taskDefault(services.data, 'compression')}>
                跟随默认 · {taskDefault(services.data, 'compression')?.label ?? '未配置或不可用'}
              </option>
              <option value="">跟随会话模型</option>
              {!follow && values.route && (
                <option value={values.route} disabled>
                  原有选择 · {unavailable ? '模型或地址已变化，请重新选择' : current?.label}
                </option>
              )}
            </select>
          </label>
          <details>
            <summary className="cursor-pointer font-medium">压缩规则与高级设置</summary>
            <div className="mt-3 grid min-w-0 gap-3">
              <CompressionGuide settings={values} />
              {!follow && (
                <label className="grid gap-1">
                  推理强度
                  <select
                    className="rounded-lg border p-2"
                    value={values.effort}
                    onChange={(e) => set({ ...values, effort: e.target.value })}
                  >
                    {['auto', 'low', 'medium', 'high'].map((v, i) => (
                      <option key={v} value={v}>
                        {['自动', '低', '中', '高'][i]}
                      </option>
                    ))}
                  </select>
                </label>
              )}
              <p>
                批次轮数、材料和输出留空时按模型自动安排。闲置时间填 0
                可关闭提前压缩。工具线索交接轮数留空时跟随保留轮数，填 0 可关闭交接。
              </p>
              <div className="grid min-w-0 grid-cols-2 gap-3 md:grid-cols-3">
                {fields.map(([name, label, min]) => (
                  <label key={name} className="grid min-w-0 content-end gap-1">
                    {label}
                    <input
                      className="min-w-0 rounded-lg border p-2"
                      type="number"
                      step={percent(name) ? 'any' : 1}
                      placeholder={
                        name === 'handoffTurns' ? '随保留轮数' : automatic(name) ? '自动' : undefined
                      }
                      value={
                        Number.isFinite(values[name]) && !(automatic(name) && values[name] === 0)
                          ? values[name]
                          : ''
                      }
                      min={min}
                      max={percent(name) ? 100 : undefined}
                      onChange={(e) =>
                        set({
                          ...values,
                          [name]:
                            name === 'handoffTurns' && !e.target.value
                              ? undefined
                              : automatic(name) && !e.target.value
                                ? 0
                                : e.target.valueAsNumber,
                        })
                      }
                    />
                  </label>
                ))}
              </div>
              <label className="grid min-w-0 gap-1">
                摘要要求
                <textarea
                  className="min-w-0 rounded-lg border p-2"
                  placeholder="留空保留阅读目标、来源、纠正、分歧及待答问题"
                  value={values.template}
                  onChange={(e) => set({ ...values, template: e.target.value })}
                />
              </label>
            </div>
          </details>
          <div className="flex flex-wrap items-center gap-3">
            <button
              type="submit"
              className="rounded-full px-4 py-2"
              style={{ background: 'var(--anx-primary)', color: 'var(--anx-on-primary)' }}
            >
              保存压缩设置
            </button>
            <button
              type="button"
              onClick={() => {
                set({ ...compressionDefaults });
                report('点击保存后生效。');
              }}
            >
              恢复默认
            </button>
            <span role="status">{notice}</span>
          </div>
        </form>
      </details>
    </section>
  );
}

export function RecalledTurns({
  sessionId,
  messages,
  jump,
}: {
  sessionId: string;
  messages: AiChatMessage[];
  jump?: (id: string) => void;
}) {
  useSyncExternalStore(watchCompression, compressionVersion);
  const items = recalledTurns(sessionId, messages);
  if (!items.length) return null;
  return (
    <details className="mx-3 max-h-48 overflow-auto rounded-xl border p-2 text-sm [overflow-wrap:anywhere]">
      <summary className="cursor-pointer">本轮回忆了 {items.length} 轮早期对话</summary>
      {items.map(({ question, answer }) => (
        <div key={question.id} className="whitespace-pre-wrap border-t py-2">
          <strong>我的问题</strong>
          <p>{question.content}</p>
          <strong>原回答</strong>
          <p>{answer.content}</p>
          {jump && (
            <button
              type="button"
              className="min-h-9 font-medium text-[var(--anx-primary)]"
              onClick={(event) => {
                const details = event.currentTarget.closest('details');
                if (details) details.open = false;
                jump(question.id);
              }}
            >
              跳到原问题
            </button>
          )}
        </div>
      ))}
    </details>
  );
}

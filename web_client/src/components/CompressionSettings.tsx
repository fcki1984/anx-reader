import { useState, useSyncExternalStore } from 'react';
import { cloudState } from '../api/cloudState';
import { useAiSettings } from './useAiSettings';
import type { AiChatMessage } from '../api/types';
import { useQuery } from '@tanstack/react-query';
import { api } from '../api/client';
import { compressionDefaults, compressionOptions, compressionKey, recalledTurns, saveCompression, watchCompression, compressionVersion, type CompressionOptions } from '../api/compaction';
import { hasTaskDefault, optionalChoices, taskDefault } from '../api/optionalModels';

const fields = [
  ['trigger', '常规触发占用（%）', 10, 100],
  ['release', '压缩后目标（%）', 5, 95],
  ['recent', '尽量保留最近轮数', 1, 100],
  ['concurrency', '同时后台压缩的会话数', 1, 10],
  ['batch', '每批次轮数', 1, 64],
  ['retries', '缩小批次重试次数', 0, 5],
  ['material', '每批材料上限（字符）', 1024, 500000],
  ['output', '摘要输出上限（tokens）', 256, 65536],
  ['timeout', '单次等待（秒）', 10, 1800],
] as const;
export function CompressionGuide({ settings }: { settings: CompressionOptions }) {
  const { trigger, release, recent, coldAfter = 30, coldTrigger = 45 } = settings;
  const cold = coldAfter > 0 && release < coldTrigger && coldTrigger < trigger;
  return (
    <div className="space-y-1 text-sm leading-relaxed text-[var(--anx-on-surface-variant)]">
      <p>此设置适用于当前云库。不会删除历史记录，尽量保留最近 {Number.isFinite(recent) ? recent : '…'} 轮原文。</p>
      <ul className="list-disc space-y-1 pl-5">
        <li><strong>工具执行中</strong>，上下文占用达到常规阈值（{Number.isFinite(trigger) ? trigger : '…'}%）才在本地归纳已结束的步骤，通常保留最近 2 步。</li>
        <li><strong>回答结束后</strong>，占用达到常规阈值时，云库会在后台生成摘要，供当前分支的下一问使用。</li>
        <li>
          <strong>{coldAfter > 0 ? `闲置 ${coldAfter} 分钟后续聊` : '继续对话时'}</strong>，
          {cold
            ? `占用达到 ${coldTrigger}% 就先生成摘要，再回答新问题。`
            : '仍按常规阈值生成摘要。'}
          {!cold && coldAfter > 0 && `只有 ${coldTrigger}% 高于压缩后目标且低于常规阈值时，才会提前压缩。`}
        </li>
      </ul>
      <p>生成摘要会额外调用模型，可能产生费用。不会向压缩模型发送过往图片和工具过程。</p>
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
            if (values.release >= values.trigger) {
              report('压缩后目标应低于触发占用。');
              return;
            }
            if (values.enabled && unavailable) {
              report('原模型或地址已变化，请重新选择。');
              return;
            }
            try {
              saveCompression(merge(follow
                ? { ...values, route: 'default', effort: 'auto', target: '' }
                : { ...values, target: unavailable ? values.target : (current?.target ?? '') }));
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
          <CompressionGuide settings={values} />
          <label className="flex items-center gap-2">
            <input
              type="checkbox"
              checked={values.recall}
              onChange={(e) => set({ ...values, recall: e.target.checked })}
            />
            按关键词回忆已压缩的对话
          </label>
          <small>从当前分支匹配最多三轮原文，仅供本次对话模型参考。不会另行请求模型。</small>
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
          <div className="grid min-w-0 grid-cols-2 gap-3 md:grid-cols-4">
            {fields.map(([name, label, min, max]) => (
              <label key={name} className="grid min-w-0 content-end gap-1">
                {label}
                <input
                  className="min-w-0 rounded-lg border p-2"
                  required
                  type="number"
                  step={name === 'trigger' || name === 'release' ? 0.5 : 1}
                  value={Number.isFinite(values[name]) ? values[name] : ''}
                  min={min}
                  max={max}
                  onChange={(e) => set({ ...values, [name]: e.target.valueAsNumber })}
                />
              </label>
            ))}
          </div>
          <label className="grid min-w-0 gap-1">
            摘要要求
            <textarea
              className="min-w-0 rounded-lg border p-2"
              placeholder="留空保留阅读目标、来源、纠正、分歧及待答问题"
              maxLength={4000}
              value={values.template}
              onChange={(e) => set({ ...values, template: e.target.value })}
            />
          </label>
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

export function RecalledTurns({ sessionId, messages }: { sessionId: string; messages: AiChatMessage[] }) {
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
        </div>
      ))}
    </details>
  );
}

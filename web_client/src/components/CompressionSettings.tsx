import { useState } from 'react';
import type { AiChatMessage } from '../api/types';
import { useQuery } from '@tanstack/react-query';
import { api } from '../api/client';
import { compressionDefaults, compressionOptions, recalledTurns, saveCompression } from '../api/compaction';

const fields = [
  ['trigger', '触发占用（%）', 10, 100],
  ['release', '压缩后目标（%）', 5, 95],
  ['recent', '至少保留最近轮数', 1, 100],
  ['concurrency', '同时后台压缩的会话数', 1, 10],
  ['batch', '每批次轮数', 1, 64],
  ['retries', '缩小批次重试次数', 0, 5],
  ['material', '每批材料上限（字符）', 1024, 500000],
  ['output', '摘要输出上限（tokens）', 256, 65536],
  ['timeout', '单次等待（秒）', 10, 1800],
] as const;
export function CompressionSettings() {
  const [values, set] = useState(compressionOptions);
  const [notice, report] = useState('');
  const services = useQuery({ queryKey: ['servicesConfig'], queryFn: () => api.getServicesConfig() });
  const targets = (services.data?.ai.providers ?? [])
    .filter((p) => p.enabled !== false && p.available !== false)
    .flatMap((p) =>
      Array.from(new Set([p.model, ...(p.models ?? [])]))
        .filter(Boolean)
        .map((model) => ({
          id: JSON.stringify([p.id, model]),
          label: p.name + ' · ' + model,
          target: JSON.stringify([p.baseUrl, p.modelProtocols?.[model] ?? p.protocol]),
        })),
    );
  const current = targets.find((t) => t.id === values.route);
  const unavailable = !!values.route && (!current || (!!values.target && current.target !== values.target));
  return (
    <section className="anx-panel p-4">
      <details>
        <summary className="cursor-pointer font-semibold">会话压缩</summary>
        <p className="mt-2 text-sm leading-relaxed" style={{ color: 'var(--anx-on-surface-variant)' }}>
          原文始终保留。自动压缩只在此浏览器的当前书库生效。回答完成并达到阈值后会额外调用模型，可能产生费用。下一问无需等待，后台繁忙时会在后续轮次再试。摘要随下一问保存，此前刷新会丢弃临时摘要。不会发送过往图片和工具过程。
        </p>
        <form
          className="mt-3 grid min-w-0 gap-3 text-sm"
          onChange={() => report('')}
          onSubmit={(e) => {
            e.preventDefault();
            if (values.release >= values.trigger) {
              report('压缩后目标应低于触发占用。');
              return;
            }
            if (values.enabled && unavailable) {
              report('原模型或地址已变化，请重新选择。');
              return;
            }
            try {
              saveCompression({ ...values, target: unavailable ? values.target : (current?.target ?? '') });
              report('已保存');
            } catch {
              report('浏览器无法保存设置。');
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
              value={unavailable ? 'unavailable' : values.route}
              onChange={(e) =>
                set({
                  ...values,
                  route: e.target.value,
                  target: targets.find((t) => t.id === e.target.value)?.target ?? '',
                })
              }
            >
              <option value="">跟随会话模型</option>
              {unavailable && (
                <option value="unavailable" disabled>
                  原模型或地址已变化，请重新选择
                </option>
              )}
              {targets.map((t) => (
                <option key={t.id} value={t.id}>
                  {t.label}
                </option>
              ))}
            </select>
          </label>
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

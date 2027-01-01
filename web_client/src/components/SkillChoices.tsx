import { useEffect, useRef, useState } from 'react';
import { useQuery } from '@tanstack/react-query';
import { enabledSkills, enableSkill, skillEvent } from '../api/skillSelection';
import { api } from '../api/client';
import { sceneOff, useSceneEnabled } from '../api/scenePermissions';
import { memoryModels } from '../api/personalMemory';
import type { CloudServicesConfig } from '../api/types';

export const methods = [
  ['inspection', '检视阅读', '说明看过哪些材料，推荐一处可以马上开始读的内容并解释原因。'],
  ['structure', '结构分析', '梳理全书要解决的问题和各部分的作用。'],
  ['terms', '术语辨析', '对比前后文，分清作者怎样使用同一个词。'],
  ['argument', '论证还原', '从结论往回找依据，分清作者明说和隐含的前提。'],
  ['comprehension', '理解核对', '把你的复述与原文对照，找出遗漏或误解。'],
  ['critique', '批判阅读', '本次分析先理解作者，再用证据、异议和反例检验论证。'],
  ['literary', '文学细读', '从场景、叙述口吻和意象读出作品的意味。'],
  ['syntopical', '主题阅读', '先列出实际有材料的书，再对照它们对同一问题的回答。'],
];

export function skillLabel(id: string) {
  return methods.find(([key]) => key === id)?.[1];
}

export function customSkillName(name: string) {
  return name.endsWith('（自定义）') || methods.some(([, label]) => label === name)
    ? name + '（自定义）'
    : name;
}

function useSkills() {
  const [values, set] = useState(enabledSkills);
  useEffect(() => {
    const refresh = () => set(enabledSkills());
    window.addEventListener(skillEvent, refresh);
    window.addEventListener('anx:cloud-state', refresh);
    return () => {
      window.removeEventListener(skillEvent, refresh);
      window.removeEventListener('anx:cloud-state', refresh);
    };
  }, []);
  return values;
}

export function TurnSkills({ ids, change }: { ids?: string[]; change: (ids?: string[]) => void }) {
  const enabled = useSkills();
  const custom = useQuery({
    queryKey: ['readingData', 'skills'],
    queryFn: () => api.listReadingData<{ name: string; body: string }>('skills'),
  });
  const items = custom.data?.items ?? [];
  const choices = [
    ...methods,
    ...items
      .filter((item) => !item.hasConflict && item.revision && enabled[item.id] === item.revision)
      .map((item) => [item.id, customSkillName(item.data.name), item.data.body]),
  ];
  const selected = choices.filter(([id]) => !ids || ids.includes(id)).map(([id]) => id);
  return (
    <details className="min-w-0 pl-3">
      <summary className="cursor-pointer">
        可用技能 · {selected.length} 项{ids ? '（已限定）' : ''}
      </summary>
      <p className="my-2 text-xs">
        模型先看到内置技能的名称和用途、自定义技能的名称。调用时才发送完整指令。
      </p>
      {choices.map(([id, name, description]) => (
        <label key={id} className="my-1 block [overflow-wrap:anywhere]">
          <input
            type="checkbox"
            checked={selected.includes(id)}
            onChange={(e) => change(e.target.checked ? [...selected, id] : selected.filter((v) => v !== id))}
          />{' '}
          {name}
          <small className="block max-h-24 overflow-auto pl-4 opacity-75">{description}</small>
        </label>
      ))}
      {ids && (
        <button type="button" className="my-2 rounded border px-2 py-1" onClick={() => change()}>
          使用全部已启用技能
        </button>
      )}
      {!selected.length && <p role="status">未选择可用技能，本次不会加载。</p>}
      {custom.isError && <p role="alert">未能读取自定义技能，请重试。</p>}
      <p className="text-xs">在「设置 → AI 设置 → 技能管理」中编辑、试用或启用自定义技能。</p>
    </details>
  );
}

export function SkillTrial({ method, config }: { method: string; config?: CloudServicesConfig }) {
  const enabled = useSceneEnabled('chat');
  const [sample, setSample] = useState('');
  const [answer, setAnswer] = useState('');
  const [error, setError] = useState('');
  const [busy, setBusy] = useState(false);
  const running = useRef<AbortController | null>(null);
  const chat = config?.ai?.scenes?.chat;
  const target = memoryModels(config?.ai?.providers ?? []).find((item) => {
    const [provider, model] = JSON.parse(item.route);
    return chat?.id === provider && chat?.model === model;
  });
  useEffect(() => {
    setAnswer('');
    setError('');
    setBusy(false);
    return () => {
      running.current?.abort();
      running.current = null;
    };
  }, [method, sample, target?.route]);
  const start = async () => {
    if (!target || !sample.trim() || !method.trim() || running.current) return;
    const request = new AbortController();
    running.current = request;
    setBusy(true);
    setAnswer('');
    setError('');
    try {
      const reply = await api.trySkill(method.trim(), sample.trim(), target.route, request.signal);
      if (!request.signal.aborted) setAnswer(reply.answer);
    } catch (e) {
      if (!request.signal.aborted) setError(e instanceof Error ? e.message : '试用失败，请重试。');
    } finally {
      if (running.current === request) {
        running.current = null;
        setBusy(false);
      }
    }
  };
  return (
    <details className="space-y-2 text-xs">
      <summary className="cursor-pointer">试用技能</summary>
      {!enabled ? <p role="status">{sceneOff('chat')}</p> : target ? (
        <p>
          仅将上面的技能指令和下方样例发给 {target.label}。会额外调用模型，不读取书库、调用工具或保存对话。
        </p>
      ) : (
        <p role="status">请先在设置中配置可用的对话模型。</p>
      )}
      <textarea
        className="w-full rounded-lg border p-2"
        aria-label="试用样例"
        placeholder="粘贴一段文字，再说明要做什么"
        value={sample}
        disabled={busy}
        rows={3}
        onChange={(e) => setSample(e.target.value)}
      />
      <button
        type="button"
        className="rounded border px-3 py-1"
        onClick={() => void start()}
        disabled={busy || !sample.trim() || !method.trim() || !target || !enabled}
      >
        {busy ? '试用中…' : '发送样例试用'}
      </button>
      {answer && (
        <p role="status" className="whitespace-pre-wrap [overflow-wrap:anywhere]">
          {answer}
        </p>
      )}
      {error && <p role="alert">{error}</p>}
    </details>
  );
}

export function SkillGuide() {
  return (
    <details className="anx-panel p-3 text-sm">
      <summary className="cursor-pointer">内置技能 · {methods.length}</summary>
      <dl>
        {methods.map(([, name, hint]) => (
          <div key={name}>
            <dt className="mt-3 font-semibold">{name}</dt>
            <dd className="mt-1 text-[13px] opacity-80">{hint}</dd>
          </div>
        ))}
      </dl>
    </details>
  );
}

export function EnableSkill({ id, revision, name }: { id: string; revision: string; name: string }) {
  const values = useSkills();
  const [error, setError] = useState(false);
  return (
    <div className="my-1">
      <label className="flex items-center gap-1">
        <input
          type="checkbox"
          checked={values[id] === revision}
          aria-label={'在当前云库启用技能 ' + name}
          onChange={(e) => {
            try {
              enableSkill(id, e.target.checked ? revision : undefined);
              setError(false);
            } catch {
              setError(true);
            }
          }}
        />
        在当前云库启用
      </label>
      {error && <span role="alert">未能保存设置，请重新连接云库后核对。</span>}
      {!!values[id] && values[id] !== revision && <p role="status">内容已更新，核对后可重新启用。</p>}
    </div>
  );
}

import { useState } from 'react';
import { enabledSkills, enableSkill } from '../api/skillSelection';

const methods = [
  ['检视阅读', '说明看过哪些材料，推荐一处可以马上开始读的内容并解释原因。'],
  ['结构分析', '梳理全书要解决的问题和各部分的作用。'],
  ['术语辨析', '对比前后文，分清作者怎样使用同一个词。'],
  ['论证还原', '从结论往回找依据，分清作者明说和隐含的前提。'],
  ['理解核对', '把你的复述与原文对照，找出遗漏或误解。'],
  ['批判阅读', '本次分析先理解作者，再用证据、异议和反例检验论证。'],
  ['文学细读', '从场景、叙述口吻和意象读出作品的意味。'],
  ['主题阅读', '先列出实际有材料的书，再对照它们对同一问题的回答。'],
];

export function SkillGuide() {
  return (
    <details className="anx-panel p-3 text-sm">
      <summary className="cursor-pointer">内置技能 · {methods.length}</summary>
      <dl>
        {methods.map(([name, hint]) => (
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
  const [values, set] = useState(enabledSkills);
  const [error, setError] = useState(false);
  return (
    <div className="my-1">
      <label className="flex items-center gap-1">
        <input
          type="checkbox"
          checked={values[id] === revision}
          aria-label={'在此浏览器启用技能 ' + name}
          onChange={(e) => {
            try {
              enableSkill(id, e.target.checked ? revision : undefined);
              set(enabledSkills());
              setError(false);
            } catch {
              setError(true);
            }
          }}
        />
        在此浏览器启用
      </label>
      {error && <span role="alert">无法保存设置，请检查站点存储。</span>}
      {!!values[id] && values[id] !== revision && <p role="status">内容已更新，核对后可重新启用。</p>}
    </div>
  );
}

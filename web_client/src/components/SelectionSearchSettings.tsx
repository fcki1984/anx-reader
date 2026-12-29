import { useEffect, useState } from 'react';
import { onReaderStateChange } from '../reader/readerState';
import {
  builtInEngines, chooseEngine, chosenEngine, chosenKey, customEngines, customKey, saveCustomEngines, searchTemplateHost,
  type SearchEngine,
} from '../reader/selectionEngines';

const blank = { name: '', template: '', id: '' };
export function SelectionSearchSettings() {
  const [custom, setCustom] = useState(customEngines);
  const engines = [...builtInEngines, ...custom];
  const [selected, setSelected] = useState(() => chosenEngine(engines));
  useEffect(() => onReaderStateChange((keys) => {
    if (!keys.includes(customKey()) && !keys.includes(chosenKey())) return;
    const updated = customEngines();
    setCustom(updated);
    setSelected(chosenEngine([...builtInEngines, ...updated]));
  }), []);
  const [draft, setDraft] = useState(blank);
  const [error, setError] = useState('');
  const host = searchTemplateHost(draft.template.trim());
  const save = (next: SearchEngine[], id = selected) => {
    try {
      if (next !== custom) saveCustomEngines(next);
      if (id !== selected) chooseEngine(id);
      setSelected(id);
      setCustom(next);
      setDraft(blank);
      setError('');
    } catch {
      setError('未能将词典设置保存到云库。');
    }
  };
  const add = () => {
    const name = draft.name.trim();
    if (!name || !host) return setError('请填写名称和含有 {query} 的完整 HTTP(S) 地址。');
    if (engines.some((engine) => engine.id !== draft.id && engine.name === name))
      return setError('已有同名词典，请换一个名称。');
    const engine = { ...draft, id: draft.id || 'custom-' + Date.now(), name, template: draft.template.trim() };
    save(draft.id ? custom.map((e) => e.id === draft.id ? engine : e) : [...custom, engine], engine.id);
  };

  return (
    <div className="space-y-2 border-t border-[var(--anx-outline-variant)] pt-3">
      <h3 className="font-semibold">选文查词与网页搜索</h3>
      <p className="text-xs opacity-75">词典和默认搜索引擎随云库保存。点击搜索后才会在新标签页打开。</p>
      <label className="block">
        默认词典或搜索引擎
        <select aria-label="默认词典或搜索引擎" className="anx-field" value={selected} onChange={(e) => save(custom, e.target.value)}>
          {engines.map((engine) => <option key={engine.id} value={engine.id}>{engine.name}</option>)}
        </select>
      </label>
      {custom.map((engine) => (
        <div className="flex items-center gap-3" key={engine.id}>
          <div className="min-w-0 flex-1 break-all">
            {engine.name} · {searchTemplateHost(engine.template)}
          </div>
          <button type="button" onClick={() => setDraft(engine)}>编辑</button>
          <button
            type="button"
            onClick={() => save(custom.filter((e) => e.id !== engine.id),
              selected === engine.id ? builtInEngines[0].id : selected)}
          >删除</button>
        </div>
      ))}
      <label className="block">
        词典名称
        <input className="anx-field" value={draft.name} maxLength={60}
          onChange={(e) => setDraft({ ...draft, name: e.target.value })} />
      </label>
      <label className="block">
        地址模板
        <input className="anx-field" value={draft.template} maxLength={2048}
          placeholder="https://example.com/search?q={query}"
          onChange={(e) => setDraft({ ...draft, template: e.target.value })} />
      </label>
      <p className="break-all text-xs opacity-75">
        {host ? '选文将发送给 ' + host + '。预览 · ' + draft.template.replaceAll('{query}', 'Anx%20Reader')
          : '用 {query} 代表选文，放在路径或查询参数里。请勿在地址里填写密钥。'}
      </p>
      <button type="button" className="min-h-10 rounded-xl border px-3" onClick={add}>
        {draft.id ? '保存' : '添加'}并设为默认
      </button>
      {draft.id && <button type="button" className="ml-3" onClick={() => setDraft(blank)}>取消编辑</button>}
      {error && <p role="alert">{error}</p>}
    </div>
  );
}

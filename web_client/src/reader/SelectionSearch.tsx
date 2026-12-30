import { openExternal } from '../nativeHost';
import { useEffect, useState } from 'react';
import { onReaderStateChange } from './readerState';
import { ExternalLink } from 'lucide-react';
import { builtInEngines, chooseEngine, chosenEngine, chosenKey, customEngines, customKey, searchTemplateHost } from './selectionEngines';

export function SelectionSearch({ text, labels = true }: { text: string; labels?: boolean }) {
  const [engines, setEngines] = useState(() => [...builtInEngines, ...customEngines()]);
  const [picked, setPicked] = useState(() => chosenEngine(engines));
  useEffect(() => onReaderStateChange((keys) => {
    if (!keys.includes(customKey()) && !keys.includes(chosenKey())) return;
    const updated = [...builtInEngines, ...customEngines()];
    setEngines(updated);
    setPicked(chosenEngine(updated));
  }), []);
  const engine = engines.find((e) => e.id === picked) ?? engines[0];
  return (
    <div className="flex min-w-0 flex-wrap items-center justify-center gap-2 p-2 text-sm">
      <select
        aria-label="网页搜索引擎"
        className="min-h-12 max-w-full truncate rounded-xl bg-[var(--anx-surface)] px-3 text-[var(--anx-on-surface)]"
        value={engine.id}
        onChange={(event) => {
          const id = event.target.value;
          chooseEngine(id);
          setPicked(id);
        }}
      >
        {engines.map(({ id, name }) => (
          <option key={id} value={id}>{name}</option>
        ))}
      </select>
      <button
        type="button"
        title="在新标签页搜索"
        aria-label="在新标签页搜索"
        className="flex min-h-12 min-w-12 items-center justify-center gap-2 rounded-xl bg-[var(--anx-primary)] px-3 text-[var(--anx-on-primary)]"
        onClick={() =>
          openExternal(engine.template.replaceAll('{query}', encodeURIComponent(text)))
        }
      >
        <ExternalLink size={20} />
        {labels && '在新标签页搜索'}
      </button>
      <p className="w-full break-all text-center text-xs">点击搜索后会将选文发送给 {searchTemplateHost(engine.template)}。</p>
    </div>
  );
}

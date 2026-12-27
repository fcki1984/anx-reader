import { useState } from 'react';
import { ExternalLink } from 'lucide-react';
import { libraryStorageKey } from '../api/client';

const engines = {
  Google: 'https://www.google.com/search?q=',
  必应: 'https://www.bing.com/search?q=',
  百度: 'https://www.baidu.com/s?wd=',
  DuckDuckGo: 'https://duckduckgo.com/?q=',
};
type Engine = keyof typeof engines;
const key = () => libraryStorageKey('selection-search-engine');

function loadEngine(): Engine {
  try {
    const id = localStorage.getItem(key());
    if (id && Object.hasOwn(engines, id)) return id as Engine;
  } catch {
    // Storage can be disabled. Searching still requires a separate click.
  }
  return 'Google';
}

export function SelectionSearch({ text, labels = true }: { text: string; labels?: boolean }) {
  const [engine, setEngine] = useState(loadEngine);
  return (
    <div className="flex flex-wrap items-center justify-center gap-2 p-2 text-sm">
      <select
        aria-label="网页搜索引擎"
        className="min-h-12 rounded-xl bg-[var(--anx-surface)] px-3 text-[var(--anx-on-surface)]"
        value={engine}
        onChange={(event) => {
          const id = event.target.value as Engine;
          setEngine(id);
          try {
            localStorage.setItem(key(), id);
          } catch {
            // Keep the choice for this selection.
          }
        }}
      >
        {Object.keys(engines).map((id) => (
          <option key={id}>{id}</option>
        ))}
      </select>
      <button
        type="button"
        title="在新标签页搜索"
        aria-label="在新标签页搜索"
        className="flex min-h-12 min-w-12 items-center justify-center gap-2 rounded-xl bg-[var(--anx-primary)] px-3 text-[var(--anx-on-primary)]"
        onClick={() =>
          window.open(engines[engine] + encodeURIComponent(text), '_blank', 'noopener,noreferrer')
        }
      >
        <ExternalLink size={20} />
        {labels && '在新标签页搜索'}
      </button>
      <p className="w-full text-center text-xs">点击搜索后会将选文发送给 {engine}。</p>
    </div>
  );
}

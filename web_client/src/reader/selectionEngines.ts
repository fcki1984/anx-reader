import { libraryStorageKey } from '../api/client';

export type SearchEngine = { id: string; name: string; template: string };
export const builtInEngines = [
  { id: 'Google', name: 'Google', template: 'https://www.google.com/search?q={query}' },
  { id: '必应', name: '必应', template: 'https://www.bing.com/search?q={query}' },
  { id: '百度', name: '百度', template: 'https://www.baidu.com/s?wd={query}' },
  { id: 'DuckDuckGo', name: 'DuckDuckGo', template: 'https://duckduckgo.com/?q={query}' },
];
const chosenKey = () => libraryStorageKey('selection-search-engine');
const customKey = () => libraryStorageKey('selection-search-templates');

export function searchTemplateHost(template: string) {
  // The text may go in a path, query or fragment, never in the destination.
  if (!/^https?:\/\/[^/?#{}]+[/?#].*\{query\}/i.test(template) ||
      /[\s\\]/.test(template) || template.length > 2048) return '';
  try {
    const url = new URL(template.replaceAll('{query}', 'sample'));
    if (url.username || url.password) return '';
    if ([...url.searchParams.keys()].some((key) =>
      /^(?:api[_-]?key|key|auth|authorization|(?:access[_-]?)?token|secret|password)$/i.test(key))) return '';
    return url.host;
  } catch {
    return '';
  }
}

export function customEngines(): SearchEngine[] {
  try {
    const saved = JSON.parse(localStorage.getItem(customKey()) ?? '[]');
    if (!Array.isArray(saved)) return [];
    return saved.filter((v) =>
      typeof v?.id === 'string' && v.id.startsWith('custom-') &&
      typeof v.name === 'string' && !!v.name.trim() &&
      typeof v.template === 'string' && !!searchTemplateHost(v.template),
    );
  } catch {
    return [];
  }
}

export function saveCustomEngines(engines: SearchEngine[]) {
  localStorage.setItem(customKey(), JSON.stringify(engines));
}

export function chosenEngine(engines: SearchEngine[]) {
  try {
    const id = localStorage.getItem(chosenKey());
    if (id && engines.some((e) => e.id === id)) return id;
  } catch {
    // Choosing an engine for one search still works without browser storage.
  }
  return builtInEngines[0].id;
}

export function chooseEngine(id: string) {
  localStorage.setItem(chosenKey(), id);
}

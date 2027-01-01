import { useLayoutEffect, useRef, useState } from 'react';
import { api } from '../api/client';
import type { FoliateBridge } from '../reader/foliateBridge';
import { isTextEdition } from './SearchSource';
import type { DraftQuote } from '../api/chatDraftParts';
import type { SearchHit } from '../api/types';
import { resultId } from './SemanticResults';

type Read = () => Promise<DraftQuote | undefined> | DraftQuote | undefined;
export type SearchChoice = { id: string; label: string; read: Read };

export function indexedPassage(hit: SearchHit): SearchChoice | undefined {
  const preview = hit.searchText ?? hit.preview;
  const matchOffset = hit.searchOffset ?? hit.matchOffset;
  const { bookKey, fileSha256, entityKey, locator, chapter, anchor,
    sectionIndex, sectionTotal, pdfRevision } = hit;
  if (hit.entityType !== 'passage' || !bookKey || !fileSha256 || !entityKey ||
      !preview?.trim() || !hit.format) return;
  const bookTitle = hit.title || '未命名';
  const source = {
    bookKey, fileSha256, entityKey, locator: locator ?? '', chapter, anchor, bookTitle,
    text: preview, format: hit.format.toLowerCase(), match: hit.snippet.match || undefined,
    matchOffset, sectionIndex, sectionTotal, pdfRevision,
  };
  return {
    id: resultId(hit), label: ['《' + bookTitle + '》', chapter].filter(Boolean).join(' · '),
    read: () => ({ text: preview, chapter, source, fromSearch: true }),
  };
}

export function textChoice(
  bridge: FoliateBridge | null, chapter: string, cfi: string, match?: string,
): SearchChoice | undefined {
  if (!match || !cfi || !bridge) return;
  return { id: cfi, label: chapter + ' · ' + match, read: async () => {
    const range = await bridge.call<{ text: string; cfi: string } | null>('readSearchPassage', cfi, match);
    if (range?.cfi && range.text) return { ...range, chapter, fromSearch: true };
  } };
}

export async function resolveTextHit(bridge: FoliateBridge | null, hit: SearchHit, term: string) {
  const text = hit.searchText ?? hit.preview;
  if (!text || !bridge) return;
  const source = await api.previewSearchEpub(hit, term);
  const cfi = isTextEdition(hit.format)
    ? await bridge.call<string | null>('resolveSearchPassage', {
        quote: source.quote, occurrence: source.occurrence, totalOccurrences: source.totalOccurrences,
      }, false)
    : source.cfi;
  if (cfi?.startsWith('epubcfi(')) return { cfi, text, chapter: hit.chapter, fromSearch: true };
}

type Selected = SearchChoice & { quote?: DraftQuote; failed?: boolean };
// Choices survive pagination and a change of search mode. Resolve only
// checked passages, in selection order, without navigating the open reader.
export function useSearchPassages(ask: (quotes: DraftQuote[]) => void) {
  const [picked, setPicked] = useState(new Map<string, Selected>());
  const [error, setError] = useState('');
  const active = useRef(false);
  useLayoutEffect(() => {
    active.current = true;
    return () => { active.current = false; };
  }, []);
  const remove = (id: string) => {
    setError('');
    setPicked(previous => {
      const next = new Map(previous);
      next.delete(id);
      return next;
    });
  };
  const toggle = async (choice: SearchChoice) => {
    if (picked.has(choice.id)) return remove(choice.id);
    setError('');
    setPicked(previous => new Map(previous).set(choice.id, choice));
    let quote: DraftQuote | undefined;
    try { quote = await choice.read(); } catch { /* Leave the row available for removal. */ }
    if (!active.current) return;
    setPicked(previous => {
      if (previous.get(choice.id) !== choice) return previous;
      const failed = !quote?.text.trim() || (!quote.source && !quote.cfi);
      const next = new Map(previous);
      if (quote && !quote.source && [...next.values()].some(p =>
        p.quote?.cfi === quote!.cfi && p.quote?.text === quote!.text)) {
        next.delete(choice.id);
        return next;
      }
      next.set(choice.id, { ...choice, quote, failed });
      return next;
    });
  };
  const rows = [...picked.values()];
  const failed = rows.some(row => row.failed);
  const busy = rows.some(row => !row.quote);
  const submit = () => {
    if (busy || failed) return;
    try { ask(rows.map(row => row.quote!)); }
    catch { setError('未能打开对话，已保留所选段落。请重试。'); }
  };
  return {
    checkbox: (choice?: SearchChoice) => choice && (
      <label className="flex min-w-8 shrink-0 cursor-pointer items-start justify-center pt-3">
        <input type="checkbox" className="size-4 accent-[var(--anx-primary)]"
          aria-label={'选取段落 · ' + choice.label}
          checked={picked.has(choice.id)} onChange={() => toggle(choice)} />
      </label>
    ),
    bar: picked.size > 0 && (
      <div className="shrink-0 border-t border-[var(--anx-outline-variant)] px-3 py-2 text-sm">
        <details className="mb-1 max-h-[28dvh] overflow-y-auto [overflow-wrap:anywhere]">
          <summary className="cursor-pointer py-1 text-[var(--anx-primary)]">查看所选原文</summary>
          {rows.map(({ id, label, quote, failed }, index) => (
            <div key={id} className="border-t border-[var(--anx-outline-variant)] py-2">
              <div className="flex items-start justify-between gap-2">
                <strong>{index + 1} · {label}</strong>
                <button type="button" className="shrink-0 underline" onClick={() => remove(id)}>移除</button>
              </div>
              <blockquote className="select-text whitespace-pre-wrap">
                {failed ? '无法核对原文，请移除此段或重新搜索。' : quote?.text || '正在核对原文…'}
              </blockquote>
            </div>
          ))}
        </details>
        {failed && <p role="alert">有段落无法核对，请展开所选原文检查。</p>}
        {error && <p role="alert" className="mb-1 [overflow-wrap:anywhere]">{error}</p>}
        <div className="flex items-center justify-between gap-2">
          <button type="button" className="p-2"
            onClick={() => { setPicked(new Map()); setError(''); }}>取消选择</button>
          <button type="button" className="anx-save px-4 py-2" disabled={busy || failed} onClick={submit}>
            {busy && !failed ? '正在核对原文…' : '一起问 AI · ' + picked.size}
          </button>
        </div>
      </div>
    ),
  };
}

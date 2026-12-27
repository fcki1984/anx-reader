import { X } from 'lucide-react';
import { useEffect, useState } from 'react';
import { api } from '../api/client';
import { translateSelection } from './translationPreferences';
import { ReadingMarkdown } from '../components/ReadingMarkdown';
import { explainText } from './explainText';
import { displayEdits } from './displayRules';
import type { DisplayRule } from './replaceNodes';

async function translate(text: string, bookKey: string, current: () => boolean) {
  const translations = [await translateSelection(text, bookKey, current)];
  const rules = await api.listReadingData<DisplayRule>('replacements').catch(() => ({ items: [] }));
  const edits = await displayEdits(translations, rules.items, bookKey, true);
  return edits[0]?.[1] ?? translations[0];
}

export function PdfSelectionResult({
  bookKey,
  source,
  context,
  explain,
  onClose,
}: {
  bookKey: string;
  source: string;
  context?: string;
  explain: boolean;
  onClose: () => void;
}) {
  const [value, setValue] = useState('');
  useEffect(() => {
    let active = true;
    // StrictMode may mount twice. Only send after the active effect survives.
    queueMicrotask(() => {
      if (!active) return;
      const task = explain ? explainText(source, bookKey, context) : translate(source, bookKey, () => active);
      task
        .then((text) => {
          if (active) setValue(text || '未返回内容。');
        })
        .catch((e) => {
          if (active) setValue(e instanceof Error ? e.message : '服务暂时不可用。');
        });
    });
    return () => {
      active = false;
    };
  }, [source, bookKey, explain, context]);
  return (
    <section className="px-4 pb-4 text-base leading-7 [overflow-wrap:anywhere]">
      <div className="flex items-center justify-between">
        <strong className="text-sm text-[var(--anx-primary)]">{explain ? '临时解释' : '划词译文'}</strong>
        <button
          type="button"
          className="grid size-12 place-items-center rounded-full"
          title="关闭结果"
          aria-label="关闭结果"
          onClick={onClose}
        >
          <X size={20} />
        </button>
      </div>
      <blockquote className="mb-2 max-h-24 overflow-auto whitespace-pre-wrap border-l-2 border-[var(--anx-primary)] pl-3 text-sm leading-relaxed">
        {source}
      </blockquote>
      <div role="status">
        <ReadingMarkdown text={value || (explain ? '正在解释…' : '正在翻译…')} />
      </div>
    </section>
  );
}

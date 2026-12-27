import { useEffect, useImperativeHandle, useRef, useState, type Ref } from 'react';
import {
  ArrowUpToLine,
  BookOpen,
  ChevronLeft,
  Copy,
  Ellipsis,
  Highlighter,
  Languages,
  MessageCircle,
  NotebookPen,
  Palette,
  Pilcrow,
  Quote,
  Replace,
  Search,
  Share2,
  Text,
  TextCursor,
  Underline,
  Undo2,
  X,
} from 'lucide-react';
import type { ReadingDataItem } from '../api/types';
import { displayEdits } from './displayRules';
import type { DisplayRule } from './replaceNodes';
import { explainText } from './explainText';
import type { FoliateBridge, SelectionPayload } from './foliateBridge';
import { SelectionSearch } from './SelectionSearch';
import { translateSelection } from './translationPreferences';
import type { useReadingMarks } from './useReadingMarks';
import { selectionActions, SelectionPalette } from './SelectionActions';

type Mode = 'range' | 'extra' | 'color' | 'translate' | 'explain' | 'search';
type Action = (value: SelectionPayload) => void;
interface Props {
  original: SelectionPayload;
  bridge: FoliateBridge | null;
  bookKey: string;
  rules: () => Promise<ReadingDataItem<DisplayRule>[]>;
  labels?: boolean;
  marks: ReturnType<typeof useReadingMarks>;
  backRef?: Ref<() => boolean>;
  reference?: boolean;
  close: () => void;
  mark: (value: SelectionPayload, color: string) => Promise<void>;
  thought?: Action;
  ask?: Action;
  replace?: Action;
  share: Action;
  stage: Action;
}

export function EpubSelectionMenu({
  original,
  bridge,
  rules,
  bookKey,
  labels = true,
  marks,
  backRef,
  reference,
  close,
  mark,
  thought,
  ask,
  replace,
  share,
  stage,
}: Props) {
  const [history, setHistory] = useState([{ value: original, scope: '' }]);
  const { value, scope } = history.at(-1)!;
  const [mode, setMode] = useState<Mode>('range');
  const [result, setResult] = useState<string>();
  const [error, setError] = useState('');
  const [busy, setBusy] = useState(false);
  const request = useRef(0);
  useEffect(
    () => () => {
      request.current++;
    },
    [],
  );
  const anchored = !value.footnote && !!value.cfi?.trim();
  const inline = mode === 'translate' || mode === 'explain';
  const reset = (next: Mode) => {
    request.current++;
    setError('');
    setResult(undefined);
    setMode(next);
  };
  useImperativeHandle(backRef, () => () => {
    if (mode === 'range') return false;
    reset(mode === 'color' || mode === 'search' ? 'extra' : 'range');
    return true;
  });
  const read = async (next: 'translate' | 'explain') => {
    if (mode === next) return reset('range');
    reset(next);
    const id = request.current;
    const current = () => request.current === id;
    const source = value.text.trim();
    try {
      let text =
        next === 'explain'
          ? await explainText(source, bookKey, value.contextText)
          : await translateSelection(source, bookKey, current);
      if (!current()) return;
      if (next === 'translate') {
        const edits = await displayEdits([text], await rules(), bookKey, true);
        if (edits.length) text = edits[0][1];
      }
      if (current()) setResult(text || '没有返回内容。');
    } catch (e) {
      if (current()) setError(String((e as Error).message || e));
    }
  };
  const adjust = async (kind: string) => {
    const undo = kind === 'restore';
    const origin = undo ? history.at(-2)?.value : kind === 'previous' ? value : original;
    if (!origin || !bridge) return;
    setError('');
    setBusy(true);
    try {
      const updated = await bridge.call<SelectionPayload & { pos?: Partial<SelectionPayload> }>(
        'adjustReaderSelection',
        origin.cfi,
        kind,
      );
      if (!updated) throw Error();
      const entry = {
        scope: undo ? history.at(-2)!.scope : kind,
        value: {
          ...updated,
          ...updated.pos,
          ...(undo ? { text: origin.text, contextText: origin.contextText } : {}),
        },
      };
      setHistory([...(undo ? history.slice(0, -2) : history), entry]);
    } catch {
      setError('当前位置无法扩展选文。');
    } finally {
      setBusy(false);
    }
  };
  const save = async (color: string) => {
    setBusy(true);
    try {
      await mark(value, color);
    } catch {
      setError('无法保存标记，请重试。');
    } finally {
      setBusy(false);
    }
  };
  const copy = async () => {
    try {
      await navigator.clipboard.writeText(value.text);
      close();
    } catch {
      setError('无法复制，请检查剪贴板权限或使用 HTTPS。');
    }
  };
  const item = selectionActions(labels);
  const more = mode === 'extra' || mode === 'color' || mode === 'search';
  const row = 'flex flex-wrap items-center justify-center p-1.5';
  const compact = anchored && thought && ask ? ' @max-[348px]:[&>button]:flex-[0_1_25%]' : '';
  return (
    <div
      role="group"
      aria-label={reference ? '参考选文操作' : '选文操作'}
      className={
        'anx-panel @container overflow-auto overscroll-contain text-[var(--anx-on-surface)] ' +
        (reference ? 'shrink-0' : 'absolute left-1/2 z-30 w-[96%] max-w-lg -translate-x-1/2 shadow-xl')
      }
      style={
        reference
          ? undefined
          : (value.bottom ?? 0.6) < 0.48
            ? {
                top: Math.max(1, (value.bottom ?? 0.3) * 100 + 2) + '%',
                maxHeight: Math.min(94, 96 - value.bottom * 100) + '%',
              }
            : { bottom: Math.min(51, Math.max(1, 102 - (value.top ?? 0.99) * 100)) + '%', maxHeight: '47%' }
      }
    >
      {reference && !inline && (
        <blockquote className="mx-3 max-h-[20dvh] overflow-auto py-2 text-sm leading-relaxed [overflow-wrap:anywhere]">
          {value.text}
        </blockquote>
      )}
      <fieldset disabled={busy} className="min-w-0">
        <div className={row + compact}>
          {item(Copy, '复制', copy)}
          {anchored && thought && item(NotebookPen, '写想法', () => thought(value))}
          {item(
            Languages,
            '翻译',
            () => read('translate'),
            mode === 'translate',
            false,
            'epub-sel-translate-btn',
          )}
          {item(BookOpen, '解释', () => read('explain'), mode === 'explain')}
          {ask && item(MessageCircle, '问 AI', () => ask(value), undefined, false, 'epub-sel-ai-btn')}
          {anchored &&
            item(marks.markType === 'highlight' ? Highlighter : Underline, '标记', () => save(marks.color))}
          {item(Ellipsis, '更多', () => reset(more ? 'range' : 'extra'), more)}
        </div>
        <div className="border-[var(--anx-outline-variant)] bg-[var(--anx-surface-container-high)] not-empty:border-t">
          {mode === 'range' && anchored && (
            <div className={row} role="group" aria-label="选文范围">
              {item(TextCursor, '选词', () => adjust('word'), scope === 'word')}
              {item(Text, '整句', () => adjust('sentence'), scope === 'sentence')}
              {item(Pilcrow, '整段', () => adjust('paragraph'), scope === 'paragraph')}
              {item(ArrowUpToLine, '加上段', () => adjust('previous'), scope === 'previous')}
              {item(Undo2, '撤销', () => adjust('restore'), undefined, history.length === 1)}
            </div>
          )}
          {mode === 'extra' && (
            <div className={row + (labels ? ' [&>button]:basis-[70px]' : '')}>
              {item(Search, '网页搜索', () => reset('search'))}
              {item(Share2, '摘录卡', () => share(value))}
              {anchored && item(Quote, '暂存为出处', () => stage(value))}
              {anchored && replace && item(Replace, '替换净化', () => replace(value))}
              {anchored && item(Palette, '标记样式', () => reset('color'))}
            </div>
          )}
          {(mode === 'color' || mode === 'search') && (
            <div className="flex items-center px-1">
              <div>{item(ChevronLeft, '返回更多', () => reset('extra'))}</div>
              {mode === 'search' ? (
                <SelectionSearch text={value.text} labels={labels} />
              ) : (
                <SelectionPalette marks={marks} labels={labels} reference={reference} save={save} />
              )}
            </div>
          )}
          {inline && (
            <div data-testid="epub-inline-translation" className="px-4 pb-4">
              <div className="flex items-center gap-2">
                <strong className="flex-1 text-sm text-[var(--anx-primary)]">
                  {mode === 'explain' ? '临时解释' : '划词译文'}
                </strong>
                <button
                  className="grid size-12 place-items-center rounded-full"
                  aria-label="关闭结果"
                  title="关闭结果"
                  onClick={() => reset('range')}
                >
                  <X size={20} />
                </button>
              </div>
              <blockquote className="mb-2 max-h-24 overflow-auto whitespace-pre-wrap border-l-2 border-[var(--anx-primary)] pl-3 text-sm leading-relaxed [overflow-wrap:anywhere]">
                {value.text}
              </blockquote>
              {!error && (
                <div
                  role="status"
                  className="select-text whitespace-pre-wrap text-base leading-7 [overflow-wrap:anywhere]"
                >
                  {result ?? (mode === 'explain' ? '正在解释…' : '正在翻译…')}
                </div>
              )}
            </div>
          )}
          {(error || marks.error) && (
            <div role="alert" className="px-4 pb-3 text-sm">
              {error || marks.error}
            </div>
          )}
        </div>
      </fieldset>
    </div>
  );
}

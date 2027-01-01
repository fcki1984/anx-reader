import { Copy, Volume2, X } from 'lucide-react';
import { useEffect, useLayoutEffect, useRef, useState } from 'react';
import { useNativeHost } from '../nativeHost';
import { NativeSpeech } from './nativeSpeech';
import { cloudAvailable } from '../api/cloudConnection';
import { claimSelectionSpeech, savedSpeech, speechProblem } from './speechSession';
import { speakLine, speechSegments } from './speechOutput';
import { SpeechPlayback } from './speechPlayback';
import { SpeechSettingsLink } from './SpeechSettingsLink';
import { speechLimit, speechLimitChanged, speechLimitKey } from './speechMemory';
import { onReaderStateChange } from './readerState';
import { api } from '../api/client';
import { ReadingMarkdown } from '../components/ReadingMarkdown';
import { TranslationLanguages } from '../components/TranslationLanguages';
import { explainText, type SelectionContext } from './explainText';
import { displayEdits } from './displayRules';
import type { DisplayRule } from './replaceNodes';
import type { ReadingDataItem } from '../api/types';
import type { AutomaticTranslation } from './useAutomaticSelection';
import { translateSelection, translationLabel, type PartialTranslation, type TranslationTarget } from './translationPreferences';

type Languages = Pick<TranslationTarget, 'sourceLang' | 'targetLang'>;
type Part = '原文' | '译文';

function useSelectionAudio(bookKey: string, source: string) {
  const [notice, setNotice] = useState('');
  const [problem, setProblem] = useState<{ part: Part; message: string }>();
  const [playing, setPlaying] = useState<Part>();
  const native = useNativeHost();
  const pending = useRef<AbortController | null>(null);
  const ownPlayback = useRef<SpeechPlayback | null>(null);
  const reset = () => {
    pending.current?.abort();
    setNotice('');
    setProblem(undefined);
  };
  useLayoutEffect(() => {
    const leave = () => {
      reset();
      ownPlayback.current?.memory.clear();
      ownPlayback.current = null;
    };
    const limit = () => ownPlayback.current?.memory.setLimit(speechLimit());
    const unsubscribe = onReaderStateChange(keys => {
      if (keys.includes(speechLimitKey())) limit();
    });
    const events = ['anx:native-leave', 'anx:cloud-paused', 'pagehide', 'offline'];
    events.forEach(event => window.addEventListener(event, leave));
    window.addEventListener(speechLimitChanged, limit);
    return () => {
      leave();
      unsubscribe();
      events.forEach(event => window.removeEventListener(event, leave));
      window.removeEventListener(speechLimitChanged, limit);
    };
  }, [bookKey, source]);

  async function play(part: Part, text: string, language: string) {
    reset();
    if (playing === part || !text.trim()) return;
    const warn = (message: string) => setProblem({ part, message });
    if (!cloudAvailable() || !navigator.onLine) return warn('云库连接已中断，请重新连接后再试听。');
    const controller = new AbortController();
    const { signal } = controller;
    pending.current = controller;
    setPlaying(part);
    signal.addEventListener('abort', () => {
      if (pending.current !== controller) return;
      pending.current = null;
      setPlaying(undefined);
    }, { once: true });
    try {
      const reader = claimSelectionSpeech(bookKey, controller);
      const options = reader?.options ?? await savedSpeech(signal);
      signal.throwIfAborted();
      const error = speechProblem(options);
      if (error) throw Error(error);
      const playback = reader?.playback ?? (ownPlayback.current ??= new SpeechPlayback(() => {}));
      const host = native ? new NativeSpeech(signal) : null;
      if (host) await host.open();
      for (const segment of speechSegments(text, options)) {
        signal.throwIfAborted();
        await speakLine(segment, { signal, options, playback, host, language, warn, selection: true });
      }
    } catch (error) {
      if (!signal.aborted) warn(error instanceof Error ? error.message : '试听失败，请检查朗读设置。');
    } finally {
      controller.abort();
    }
  }

  async function copy(part: Part, text: string) {
    try {
      await navigator.clipboard.writeText(text);
      setNotice('已复制' + part);
    } catch {
      setNotice('无法复制，请检查剪贴板权限或使用 HTTPS。');
    }
  }
  function tools(part: Part, text: string, lang: string, allowCopy: boolean) {
    const title = playing === part ? '停止试听' : '试听' + part;
    return (
      <>
        <div className="flex items-center gap-3 text-xs">
          <button type="button" className="flex min-h-10 items-center gap-1" title={title}
            onClick={() => void play(part, text, lang)}><Volume2 size={16} />{title}</button>
          {allowCopy && <button type="button" className="flex min-h-10 items-center gap-1" title={'复制' + part}
            onClick={() => void copy(part, text)}><Copy size={16} />复制{part}</button>}
        </div>
        {problem?.part === part && (
          <p role="alert" className="text-xs">{problem.message} <SpeechSettingsLink /></p>
        )}
      </>
    );
  }
  return { tools, notice, reset };
}

export function SelectionResult({
  bookKey, source, context, explain, onClose, rules, allowCopy = true, automatic,
}: {
  bookKey: string;
  source: string;
  context?: SelectionContext;
  explain: boolean;
  onClose: () => void;
  rules?: () => Promise<ReadingDataItem<DisplayRule>[]>;
  allowCopy?: boolean;
  automatic?: AutomaticTranslation;
}) {
  const [value, setValue] = useState('');
  const [ruleIssue, setRuleIssue] = useState<{ message: string; retry: () => void }>();
  const [error, setError] = useState('');
  const [target, setTarget] = useState<TranslationTarget>();
  const [languages, setLanguages] = useState<Languages>();
  const [retry, setRetry] = useState<{ languages?: Languages; destination?: string; resume?: PartialTranslation }>();
  const [partial, setPartial] = useState<PartialTranslation & { displayed: string[] }>();
  const [retrying, setRetrying] = useState(false);
  const audio = useSelectionAudio(bookKey, source);
  const rulesRef = useRef(rules);
  rulesRef.current = rules;
  useLayoutEffect(() => {
    setValue('');
    setError('');
    setTarget(undefined);
    setLanguages(undefined);
    setPartial(undefined);
    setRetry(undefined);
    setRetrying(false);
  }, [source, bookKey, context, explain]);
  useEffect(() => {
    let active = true;
    setRuleIssue(undefined);
    // StrictMode's discarded mount must never send a second request.
    async function run() {
      if (!active) return;
      try {
        let missing: PartialTranslation | undefined;
        const text = explain
          ? await explainText(source, bookKey, context)
          : await translateSelection(source, bookKey, () => active, {
              ...(retry ?? automatic),
              onPartial: (result) => { missing = result; },
              onTarget: (profile) => {
                if (!active) return;
                setTarget(profile);
                setLanguages({ sourceLang: profile.sourceLang, targetLang: profile.targetLang });
              },
            });
        if (!active) return;
        const render = async (again: boolean) => {
          if (!active) return;
          const lines = missing ? missing.parts.map(part => part.translation) : [text];
          if (!explain) {
            setRuleIssue(undefined);
            const report = (message: string) => {
              if (active) setRuleIssue({ message, retry: () => void render(true) });
            };
            try {
              const edits = rulesRef.current
                ? await rulesRef.current()
                : (await api.listReadingData<DisplayRule>('replacements')).items;
              if (!active) return;
              for (const [i, line] of await displayEdits(lines, edits, bookKey, true, report, again)) {
                if (lines[i]) lines[i] = line;
              }
            } catch {
              report('未能读取替换规则，已保留原译文。');
            }
          }
          if (!active) return;
          setPartial(missing && { ...missing, displayed: lines });
          setValue(missing ? '' : lines[0]);
          setError(missing || lines[0].trim() ? '' : '没有返回内容。');
        };
        await render(false);
      } catch (e) {
        if (active) setError(e instanceof Error ? e.message : '服务暂时不可用。');
      } finally {
        if (active) setRetrying(false);
      }
    }
    queueMicrotask(() => void run());
    return () => { active = false; };
  }, [source, bookKey, explain, context, retry]);

  return (
    <section className="px-4 pb-4 text-base leading-7 [overflow-wrap:anywhere]">
      <div className="flex items-center justify-between gap-2">
        <strong className="text-sm text-[var(--anx-primary)]">{explain ? '临时解释' : '选文译文'}</strong>
        {target && <span className="min-w-0 flex-1 truncate text-xs">{translationLabel(target)}</span>}
        <button type="button" className="grid size-12 place-items-center rounded-full"
          title="关闭结果" aria-label="关闭结果" onClick={() => { audio.reset(); onClose(); }}><X size={20} /></button>
      </div>
      {!explain && languages && (
        <div className="mb-2 flex items-center gap-1 text-xs">
          {(['sourceLang', 'targetLang'] as const).map((field) => (
            <select key={field} className="anx-field min-w-0 flex-1"
              aria-label={field === 'sourceLang' ? '本次源语言' : '本次目标语言'}
              value={languages[field]}
              onChange={(e) => {
                audio.reset();
                setLanguages({ ...languages, [field]: e.target.value });
              }}>
              <TranslationLanguages value={languages[field]} source={field === 'sourceLang'} />
            </select>
          ))}
          <button type="button" className="min-h-10 rounded-xl border px-2" onClick={() => {
            audio.reset();
            setValue('');
            setError('');
            setPartial(undefined);
            setRetrying(false);
            setRetry({ languages, destination: target?.destination });
          }}>重新翻译</button>
        </div>
      )}
      <blockquote className="max-h-24 overflow-auto whitespace-pre-wrap border-l-2 border-[var(--anx-primary)] pl-3 text-sm leading-relaxed">
        {source}
      </blockquote>
      {!explain && audio.tools('原文', source, target?.sourceLang ?? 'auto', allowCopy)}
      {error && <div role="alert" className="text-sm">{error}</div>}
      {partial && target && (
        <div>
          <div role="status" className="text-sm">
            {retrying ? '正在重试缺失的译文…' :
              `共 ${partial.parts.length} 段，${partial.parts.filter(p => !p.translation).length} 段未译。已保留其余译文。`}
          </div>
          <button type="button" className="min-h-10 rounded-xl border px-2 text-sm" disabled={retrying}
            onClick={() => {
              audio.reset();
              setError('');
              setRetrying(true);
              setRetry({ languages: { sourceLang: target.sourceLang, targetLang: target.targetLang },
                destination: target.destination, resume: partial });
            }}>仅重试未译段落</button>
          <ol className="space-y-2 whitespace-pre-wrap">
            {partial.parts.map(({ source: original, translation }, i) => (
              <li key={i} className="select-text">
                <span className="block text-xs opacity-70">第 {i + 1} 段 · {translation ? '译文' : '未译，以下为原文'}</span>
                {translation ? partial.displayed[i] : original}
              </li>
            ))}
          </ol>
        </div>
      )}
      {!error && !partial && (
        <div role="status" className="select-text whitespace-pre-wrap">
          {explain ? <ReadingMarkdown text={value || '正在解释…'} /> : value || '正在翻译…'}
        </div>
      )}
      {ruleIssue && <p role="alert" className="text-sm">{ruleIssue.message}
        <button type="button" className="px-2 py-2" onClick={ruleIssue.retry}>重试替换</button>
      </p>}
      {!explain && value && audio.tools('译文', value, target?.targetLang ?? '', allowCopy)}
      {audio.notice && <p role="status" className="text-xs">{audio.notice}</p>}
    </section>
  );
}

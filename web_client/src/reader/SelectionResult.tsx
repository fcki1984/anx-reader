import { Copy, Volume2, X } from 'lucide-react';
import { useEffect, useRef, useState } from 'react';
import { useNativeHost } from '../nativeHost';
import { NativeSpeech, systemVoices } from './nativeSpeech';
import { api } from '../api/client';
import { ReadingMarkdown } from '../components/ReadingMarkdown';
import { TranslationLanguages } from '../components/TranslationLanguages';
import { explainText } from './explainText';
import { displayEdits } from './displayRules';
import type { DisplayRule } from './replaceNodes';
import type { ReadingDataItem } from '../api/types';
import type { AutomaticTranslation } from './useAutomaticSelection';
import { translateSelection, translationLabel, type TranslationTarget } from './translationPreferences';

type Languages = Pick<TranslationTarget, 'sourceLang' | 'targetLang'>;
type Part = '原文' | '译文';

function useSelectionAudio() {
  const [notice, setNotice] = useState('');
  const [playing, setPlaying] = useState<Part>();
  const speech = useRef<SpeechSynthesisUtterance | null>(null);
  const native = useNativeHost();
  const pending = useRef<AbortController | null>(null);
  const stop = () => {
    pending.current?.abort();
    pending.current = null;
    if (!speech.current) return;
    speech.current = null;
    window.speechSynthesis?.cancel();
  };
  useEffect(() => {
    window.addEventListener('anx:native-leave', stop);
    window.addEventListener('anx:cloud-paused', stop);
    window.addEventListener('pagehide', stop);
    window.addEventListener('offline', stop);
    return () => {
      stop();
      window.removeEventListener('anx:native-leave', stop);
      window.removeEventListener('anx:cloud-paused', stop);
      window.removeEventListener('pagehide', stop);
      window.removeEventListener('offline', stop);
    };
  }, []);
  function play(part: Part, text: string, language: string) {
    stop();
    setNotice('');
    setPlaying(undefined);
    if (playing === part) return;
    const lang = language !== 'auto' ? language :
      /[\p{Script=Hiragana}\p{Script=Katakana}]/u.test(text) ? 'ja' :
      /\p{Script=Hangul}/u.test(text) ? 'ko' :
      /\p{Script=Han}/u.test(text) ? 'zh' : '';
    if (native) {
      const controller = new AbortController();
      pending.current = controller;
      setPlaying(part);
      const host = new NativeSpeech(controller.signal);
      void (async () => {
        try {
          const voices = await systemVoices(controller.signal);
          if (controller.signal.aborted) return;
          const voice = voices.find(v => v[2] === lang) ??
            voices.find(v => !lang || v[2].split('-')[0] === lang.split('-')[0]);
          if (!voice) return setNotice('未找到对应的本地语音，请检查系统音色和选文语言。');
          await host.open();
          await host.play({ text, voice: voice[0], rate: 1, pitch: 1, volume: 1 });
        } catch (error) {
          if (!controller.signal.aborted) setNotice(error instanceof Error ? error.message : '试听失败');
        } finally {
          host.close();
          if (pending.current === controller) {
            pending.current = null;
            setPlaying(undefined);
          }
        }
      })();
      return;
    }
    const synth = window.speechSynthesis;
    if (!synth || !window.SpeechSynthesisUtterance) return setNotice('此浏览器不支持语音试听。');
    if (synth.speaking || synth.pending) return setNotice('请先停止正在播放的朗读。');
    const voices = synth.getVoices().filter((v) => v.localService);
    const voice = voices.find((v) => v.lang === lang) ??
      voices.find((v) => lang ? v.lang.split('-')[0] === lang.split('-')[0] : v.default) ??
      (!lang ? voices[0] : undefined);
    if (!voice) return setNotice('未找到对应的本地语音，请检查系统音色和选文语言。');
    const utterance = new SpeechSynthesisUtterance(text);
    utterance.voice = voice;
    utterance.lang = voice.lang;
    const done = (failed: boolean) => {
      if (speech.current !== utterance) return;
      speech.current = null;
      setPlaying(undefined);
      if (failed) setNotice('试听失败，请检查系统语音服务。');
    };
    utterance.onend = () => done(false);
    utterance.onerror = () => done(true);
    speech.current = utterance;
    setPlaying(part);
    try { synth.speak(utterance); } catch { done(true); }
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
      <div className="flex items-center gap-3 text-xs">
        <button type="button" className="flex min-h-10 items-center gap-1" title={title}
          onClick={() => play(part, text, lang)}><Volume2 size={16} />{title}</button>
        {allowCopy && <button type="button" className="flex min-h-10 items-center gap-1" title={'复制' + part}
          onClick={() => void copy(part, text)}><Copy size={16} />复制{part}</button>}
      </div>
    );
  }
  return { tools, notice, reset: () => { stop(); setPlaying(undefined); setNotice(''); } };
}

export function SelectionResult({
  bookKey, source, context, explain, onClose, rules, allowCopy = true, automatic,
}: {
  bookKey: string;
  source: string;
  context?: string;
  explain: boolean;
  onClose: () => void;
  rules?: () => Promise<ReadingDataItem<DisplayRule>[]>;
  allowCopy?: boolean;
  automatic?: AutomaticTranslation;
}) {
  const [value, setValue] = useState('');
  const [error, setError] = useState('');
  const [target, setTarget] = useState<TranslationTarget>();
  const [languages, setLanguages] = useState<Languages>();
  const [retry, setRetry] = useState<{ languages?: Languages; destination?: string }>();
  const audio = useSelectionAudio();
  const rulesRef = useRef(rules);
  rulesRef.current = rules;
  useEffect(() => {
    let active = true;
    // StrictMode's discarded mount must never send a second request.
    async function run() {
      if (!active) return;
      try {
        let text = explain
          ? await explainText(source, bookKey, context)
          : await translateSelection(source, bookKey, () => active, {
              ...(retry ?? automatic),
              onTarget: (profile) => {
                if (!active) return;
                setTarget(profile);
                setLanguages({ sourceLang: profile.sourceLang, targetLang: profile.targetLang });
              },
            });
        if (!active) return;
        if (!explain) {
          const edits = rulesRef.current
            ? await rulesRef.current()
            : await api.listReadingData<DisplayRule>('replacements').then((r) => r.items).catch(() => []);
          if (!active) return;
          text = (await displayEdits([text], edits, bookKey, true))[0]?.[1] ?? text;
        }
        if (active) setValue(text || '没有返回内容。');
      } catch (e) {
        if (active) setError(e instanceof Error ? e.message : '服务暂时不可用。');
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
          title="关闭结果" aria-label="关闭结果" onClick={onClose}><X size={20} /></button>
      </div>
      {!explain && languages && (
        <div className="mb-2 flex items-center gap-1 text-xs">
          {(['sourceLang', 'targetLang'] as const).map((field) => (
            <select key={field} className="anx-field min-w-0 flex-1"
              aria-label={field === 'sourceLang' ? '本次源语言' : '本次目标语言'}
              value={languages[field]}
              onChange={(e) => setLanguages({ ...languages, [field]: e.target.value })}>
              <TranslationLanguages value={languages[field]} source={field === 'sourceLang'} />
            </select>
          ))}
          <button type="button" className="min-h-10 rounded-xl border px-2" onClick={() => {
            audio.reset();
            setValue('');
            setError('');
            setRetry({ languages, destination: target?.destination });
          }}>重新翻译</button>
        </div>
      )}
      <blockquote className="max-h-24 overflow-auto whitespace-pre-wrap border-l-2 border-[var(--anx-primary)] pl-3 text-sm leading-relaxed">
        {source}
      </blockquote>
      {!explain && audio.tools('原文', source, languages?.sourceLang ?? 'auto', allowCopy)}
      {error ? <div role="alert" className="text-sm">{error}</div> : (
        <div role="status" className="select-text whitespace-pre-wrap">
          {explain ? <ReadingMarkdown text={value || '正在解释…'} /> : value || '正在翻译…'}
        </div>
      )}
      {!explain && value && audio.tools('译文', value, target?.targetLang ?? '', allowCopy)}
      {audio.notice && <p role="status" className="text-xs">{audio.notice}</p>}
    </section>
  );
}

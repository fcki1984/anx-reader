import { useEffect, useState } from 'react';
import type { TtsServiceConfig } from '../api/types';
import { useNativeHost } from '../nativeHost';
import { systemVoices } from './nativeSpeech';
import { aliyunVoices } from './aliyunVoices';

type Engine = TtsServiceConfig['engine'];
type Voice = [id: string, label: string, locale: string];

// The proxy only synthesizes speech. Offer offline suggestions, never query a
// provider on opening the list or assume a compatible model accepts every ID.
const suggestions: Record<Exclude<Engine, 'browser'>, Voice[]> = {
  aliyun: aliyunVoices,
  openai: ['Alloy', 'Ash', 'Coral', 'Echo', 'Fable', 'Nova', 'Onyx', 'Sage', 'Shimmer'].map((name) => [
    name.toLowerCase(),
    name,
    'en-US',
  ]),
  azure: [
    ['zh-CN-XiaoxiaoNeural', '晓晓', 'zh-CN'],
    ['en-US-JennyNeural', 'Jenny', 'en-US'],
  ],
  custom: [],
};

const languages = Intl.DisplayNames && new Intl.DisplayNames(['zh'], { type: 'language' });
function language(locale: string) {
  try {
    if (locale === 'zh-CN') return '简体中文';
    if (locale === 'zh-TW') return '繁体中文';
    if (locale === 'und') return '语言未知';
    return languages?.of(locale) || locale;
  } catch {
    return locale || '语言未知';
  }
}

export function SpeechVoicePicker({
  engine,
  value,
  onChange,
  compact = false,
  preview = false,
  disabled = false,
}: {
  engine: Engine;
  value: string;
  onChange: (id: string) => void;
  compact?: boolean;
  preview?: boolean;
  disabled?: boolean;
}) {
  const local = engine === 'browser';
  const native = useNativeHost();
  const [voices, setVoices] = useState<Voice[]>([]);
  const [loaded, setLoaded] = useState(false);
  const [filter, setFilter] = useState('');
  useEffect(() => {
    if (!local) return;
    if (native) {
      setLoaded(false);
      const request = new AbortController();
      void systemVoices(request.signal).then(result => {
        if (!request.signal.aborted) { setVoices(result); setLoaded(true); }
      });
      return () => request.abort();
    }
    const synth = window.speechSynthesis;
    const update = () =>
      setVoices(
        (synth?.getVoices() ?? []).map((v) => [
          v.voiceURI,
          v.name + (v.localService ? ' · 本地' : ' · 在线'),
          v.lang.replaceAll('_', '-') || 'und',
        ]),
      );
    update();
    synth?.addEventListener?.('voiceschanged', update);
    return () => synth?.removeEventListener?.('voiceschanged', update);
  }, [local, native]);

  const choices = local ? voices : suggestions[engine];
  const locales = Array.from(new Set(choices.map((v) => v[2]))).sort();
  const active = locales.includes(filter) ? filter : '';
  const shown = choices.filter((v) => !active || active === v[2]);
  const selected = choices.find((v) => v[0] === value);
  const title = preview ? '试听音色' : local ? '系统音色' : '在线音色';
  const field = compact ? 'min-w-0 rounded-lg bg-[var(--anx-surface)] p-1.5' : 'anx-field min-w-0';
  return (
    <div className={compact ? 'flex w-full flex-wrap gap-1.5' : 'w-full space-y-2'}>
      {local || choices.length > 0 ? (
        <div className="flex w-full flex-wrap items-center gap-1.5">
          {locales.length > 1 && (
            <select
              className={field + ' flex-[1_1_6rem]'}
              disabled={disabled}
              aria-label="音色语言"
              value={active}
              onChange={(e) => setFilter(e.target.value)}
            >
              <option value="">全部语言</option>
              {locales.map((locale) => (
                <option key={locale} value={locale}>
                  {language(locale)}
                </option>
              ))}
            </select>
          )}
          <select
            className={field + ' flex-[2_1_9rem]'}
            aria-label={local ? title : '音色示例'}
            disabled={disabled}
            value={local || selected ? value : ''}
            onChange={(e) => onChange(e.target.value)}
          >
            {local ? (
              <option value="">{native && loaded && !voices.length
                ? '未找到本地音色，请先在系统中安装'
                : native && voices.length ? '系统音色 · ' + voices[0][1] : '系统默认音色'}</option>
            ) : (
              <option value="" disabled>
                选择音色示例
              </option>
            )}
            {value && selected && !shown.includes(selected) && (
              <option value={value}>
                当前 · {selected[1]} · {selected[2]}
              </option>
            )}
            {local && value && !selected && <option value={value}>{value} · 此设备音色不可用{native ? '，请重新选择' : '，暂用系统默认音色'}</option>}
            {shown.map(([id, name, locale]) => (
              <option key={id} value={id}>
                {name} · {locale}
              </option>
            ))}
          </select>
        </div>
      ) : null}
      {!local && (
        <input
          className={field + ' w-full'}
          aria-label={title}
          placeholder="手填音色 ID"
          required={!compact && !preview}
          disabled={disabled}
          value={value}
          onChange={(e) => onChange(e.target.value)}
        />
      )}
    </div>
  );
}

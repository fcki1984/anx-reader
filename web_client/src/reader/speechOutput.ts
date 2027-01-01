import type { NativeSpeech } from './nativeSpeech';
import { speechClip, SpeechPlayback } from './speechPlayback';
import type { SpeechOptions } from './speechSession';

type Describe = (text: string) => ReturnType<typeof speechClip>;
type Output = {
  signal: AbortSignal;
  options: SpeechOptions;
  playback: SpeechPlayback;
  host?: NativeSpeech | null;
  language?: string;
  selection?: boolean;
  warn: (warning: string) => void;
  narrating?: { current: boolean };
  onPlaying?: (describe: Describe) => void;
  onPause?: () => void;
  onAudio?: (player: HTMLAudioElement | null) => void;
  onSpeaking?: (speaking: boolean) => void;
  getVolume?: () => number;
  onNativePlaying?: () => void;
  onNativeEnd?: (host: NativeSpeech) => void;
};

function languageOf(text: string, language?: string) {
  if (language === undefined) return '';
  if (language && language.toLowerCase() !== 'auto') return language;
  if (/[\p{Script=Hiragana}\p{Script=Katakana}]/u.test(text)) return 'ja';
  if (/\p{Script=Hangul}/u.test(text)) return 'ko';
  if (/\p{Script=Han}/u.test(text)) return 'zh';
  if (/\p{Script=Arabic}/u.test(text)) return 'ar';
  if (/\p{Script=Cyrillic}/u.test(text)) return 'ru';
  if (/\p{Script=Latin}/u.test(text)) return 'en';
  return '';
}

const normalize = (locale: string) => locale.toLowerCase().replaceAll('_', '-');

function chooseVoice(
  voices: { id: string; locale: string; local: boolean; preferred?: boolean }[],
  id: string, language: string, warn: Output['warn'],
) {
  if (id) {
    const chosen = voices.findIndex(v => v.id === id);
    if (chosen >= 0) return chosen;
    warn('未找到所选音色，本次使用系统默认音色。');
  }
  // An explicitly selected system voice can be network-backed. With no
  // explicit choice, don't silently send a selection to a browser cloud voice.
  const lang = normalize(language);
  const matching = voices.filter(v =>
    v.local && (!lang || normalize(v.locale).split('-')[0] === lang.split('-')[0]));
  const exact = lang ? matching.filter(v => normalize(v.locale) === lang) : [];
  const candidates = exact.length ? exact : matching;
  const voice = candidates.find(v => v.preferred) ?? candidates[0];
  if (!voice) throw Error('未找到对应的本地语音，请检查系统音色和语言。');
  return voices.indexOf(voice);
}

// A first visit to the translation popup may precede the browser's lazy
// voice discovery. Don't report a missing voice until it has had time to load.
function waitForVoices(synth: SpeechSynthesis, signal: AbortSignal) {
  return new Promise<SpeechSynthesisVoice[]>(resolve => {
    const finish = () => {
      clearTimeout(timer);
      signal.removeEventListener('abort', finish);
      synth.removeEventListener('voiceschanged', finish);
      resolve(signal.aborted ? [] : synth.getVoices());
    };
    const timer = window.setTimeout(finish, 1500);
    signal.addEventListener('abort', finish, { once: true });
    synth.addEventListener('voiceschanged', finish);
  });
}

// Own a single utterance. Cancellation also settles its promise on browsers
// where speechSynthesis.cancel() does not dispatch an end or error event.
function play(
  signal: AbortSignal,
  start: () => void | Promise<void>,
  media: HTMLAudioElement | SpeechSynthesisUtterance,
  narrating?: { current: boolean },
  onPlaying?: () => void,
  onPause?: () => void,
) {
  return new Promise<void>((resolve, reject) => {
    let finished = false;
    const active = () => {
      if (finished) return;
      if (narrating) narrating.current = true;
      onPlaying?.();
    };
    const inactive = () => {
      if (narrating && !finished) narrating.current = false;
    };
    const finish = (error?: Error) => {
      if (finished) return;
      inactive();
      finished = true;
      signal.removeEventListener('abort', abort);
      media.onerror = null;
      media.onpause = null;
      if (media instanceof HTMLAudioElement) {
        media.onended = media.onplaying = media.onwaiting = null;
      } else {
        media.onend = media.onstart = media.onresume = null;
      }
      if (error) reject(error);
      else resolve();
    };
    const abort = () => {
      finish(new Error('已停止'));
      if (media instanceof HTMLAudioElement) media.pause();
      else window.speechSynthesis?.cancel();
    };
    signal.addEventListener('abort', abort);
    media.onpause = () => {
      inactive();
      // HTML media also emits pause immediately before a natural end.
      if (media instanceof HTMLAudioElement && media.paused && !media.ended) onPause?.();
    };
    if (media instanceof HTMLAudioElement) {
      media.onended = () => finish();
      media.onplaying = active;
      media.onwaiting = inactive;
    } else {
      media.onend = () => finish();
      media.onstart = media.onresume = active;
    }
    media.onerror = () => finish(new Error('播放失败，请检查音频或更换音色后重试'));
    try {
      Promise.resolve(start()).catch(() => finish(new Error('无法播放音频，请检查权限后重试')));
    } catch {
      finish(new Error('无法播放音频，请检查权限后重试'));
    }
  });
}

// The caller owns transport controls and the narration cursor. One call plays
// one piece of text. Only the book player supplies an onPlaying prefetch hook.
export async function speakLine(text: string, output: Output) {
  const { signal, options, host, playback, warn } = output;
  const { local, config, voice, rate, pitch, version } = options;
  const volume = () => output.getVolume?.() ?? options.volume;
  signal.throwIfAborted();
  if (host) await host.ready();
  if (local) {
    const language = languageOf(text, output.language);
    if (host) {
      const voices = await host.voices();
      signal.throwIfAborted();
      const index = chooseVoice(voices.map(([id, , locale]) => ({ id, locale, local: true })), voice, language, warn);
      await host.play({ text, voice: voices[index][0], rate, pitch, volume: volume() }, output.onNativePlaying);
      output.onNativeEnd?.(host);
      return;
    }
    const synth = window.speechSynthesis;
    if (!synth || !window.SpeechSynthesisUtterance) throw Error('浏览器不支持语音，请检查系统语音服务。');
    if (output.selection && (synth.speaking || synth.pending)) {
      throw Error('请先停止正在播放的朗读。');
    }
    let voices = synth.getVoices();
    if (!voices.length && typeof synth.addEventListener === 'function') {
      voices = await waitForVoices(synth, signal);
      signal.throwIfAborted();
    }
    const index = chooseVoice(voices.map(v => ({
      id: v.voiceURI, locale: v.lang, local: v.localService, preferred: v.default,
    })), voice, language, warn);
    const chosen = voices[index];
    const utterance = new SpeechSynthesisUtterance(text);
    utterance.voice = chosen;
    utterance.lang = chosen.lang;
    utterance.rate = rate;
    utterance.pitch = pitch;
    utterance.volume = volume();
    output.onSpeaking?.(true);
    try {
      await play(signal, () => {
        synth.resume?.();
        synth.speak(utterance);
      }, utterance, output.narrating);
    } finally {
      if (!signal.aborted) output.onSpeaking?.(false);
    }
    return;
  }
  if (!config) throw Error('无法读取朗读设置。');
  const describe = (line: string) => speechClip(config, voice, rate, pitch, line, version);
  const clip = describe(text);
  const blob = await playback.take(clip, signal);
  signal.throwIfAborted();
  const playing = () => output.onPlaying?.(describe);
  if (host) {
    await host.play({ audio: blob, volume: volume(), rate: clip.clientRate ? rate : 1 },
      () => { output.onNativePlaying?.(); playing(); });
    output.onNativeEnd?.(host);
    return;
  }
  const url = URL.createObjectURL(blob);
  try {
    const player = new Audio(url);
    output.onAudio?.(player);
    player.volume = volume();
    if (clip.clientRate) player.playbackRate = rate;
    await play(signal, () => player.play(), player, output.narrating, playing, output.onPause);
  } catch (e) {
    if (!signal.aborted) playback.forget(clip.id);
    throw e;
  } finally {
    if (!signal.aborted) output.onAudio?.(null);
    URL.revokeObjectURL(url);
  }
}

// Browser utterances can stall on long paragraphs. Keep requests bounded
// below provider limits, prefer complete sentences, and never split a pair
// of UTF-16 surrogates. The caller requests the next part only after 'ended'.
export function* speechSegments(text: string, options: SpeechOptions) {
  const size = options.local || options.config?.engine === 'aliyun' ? 256 : 1024;
  for (let start = 0; start < text.length;) {
    let end = Math.min(text.length, start + size);
    if (end < text.length) {
      const part = text.slice(start, end);
      const boundary = Math.max(part.lastIndexOf('。'), part.lastIndexOf('！'), part.lastIndexOf('？'),
        part.lastIndexOf('\n'), part.lastIndexOf('. '), part.lastIndexOf('! '), part.lastIndexOf('? '));
      const split = boundary >= size / 2 ? boundary : part.lastIndexOf(' ');
      if (split >= size / 2) end = start + split + 1;
      else if (/[\uD800-\uDBFF]/.test(text[end - 1])) end--;
    }
    const segment = text.slice(start, end);
    if (segment.trim()) yield segment;
    start = end;
  }
}

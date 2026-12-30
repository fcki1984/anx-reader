import { useNativeHost } from '../nativeHost';
import { NativeSpeech } from './nativeSpeech';
import { cloudState } from '../api/cloudState';
import { cloudAvailable } from '../api/cloudConnection';
import { onReaderStateChange } from './readerState';
import { useLayoutEffect, useImperativeHandle, type Ref, useEffect, useRef, useState } from 'react';
import { useSharedPreferences } from '../theme/sharedPreferences';
import { useQuery } from '@tanstack/react-query';
import {
  ChevronDown,
  ChevronFirst,
  ChevronLast,
  Pause,
  Play,
  SkipBack,
  SkipForward,
  Square,
  Timer,
  X,
} from 'lucide-react';
import { api, ApiError, libraryStorageKey } from '../api/client';
import type { TtsServiceConfig } from '../api/types';
import { SpeechVoicePicker } from './SpeechVoicePicker';
import { speechLimit, speechLimitChanged, speechLimitKey } from './speechMemory';
import { speechClip, SpeechPlayback } from './speechPlayback';

interface Narration {
  ttsHere(): Promise<string>;
  ttsFromCfi?(cfi: string): Promise<string>;
  ttsNext(highlight?: boolean): Promise<string>;
  ttsPeekNext?(signal: AbortSignal): Promise<string>;
  ttsCancelMove?(): void;
  onTtsNavigate?(stop: () => void): () => void;
  ttsPrev(): Promise<string>;
  ttsNextSection?(): Promise<string>;
  ttsPrevSection?(): Promise<string>;
  ttsStop(): Promise<void>;
}
interface Props {
  bridge: Narration | null;
  closing?: boolean;
  backRef?: Ref<() => void>;
  onClose: () => void;
  initialCfi?: string;
  section?: '页' | '章';
  narrating?: { current: boolean };
  preview?: TtsServiceConfig;
  settingsVoice?: string;
}

const speechKey = (key: 'volume' | 'voice') => libraryStorageKey('speech.' + key);
export const browserVoice = () => cloudState.getItem(speechKey('voice')) ?? '';
export const saveBrowserVoice = (voice: string) => cloudState.setItem(speechKey('voice'), voice);
export const systemVoiceKey = () => speechKey('voice');
function savedVolume() {
  const value = Number(cloudState.getItem(speechKey('volume')) ?? 1);
  return Number.isFinite(value) && value >= 0 && value <= 1 ? value : 1;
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
    const abort = () => finish(new Error('已停止'));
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
    Promise.resolve(start()).catch(() => finish(new Error('无法播放音频，请检查权限后重试')));
  });
}

const sample: Narration = {
  ttsHere: async () => '',
  ttsNext: async () => '',
  ttsPrev: async () => '',
  ttsStop: async () => {},
};

export function SpeechPreview({
  config,
  closing,
  settingsVoice,
}: {
  config: TtsServiceConfig;
  closing?: boolean;
  settingsVoice?: string;
}) {
  return (
    <TtsControlBar
      closing={closing}
      bridge={sample}
      onClose={() => {}}
      preview={config}
      settingsVoice={settingsVoice}
    />
  );
}

export function TtsControlBar({
  bridge,
  backRef,
  closing = false,
  onClose,
  initialCfi,
  section = '章',
  narrating,
  preview,
  settingsVoice,
}: Props) {
  const [state, setState] = useState<'idle' | 'playing' | 'paused' | 'retry'>('idle');
  const native = useNativeHost();
  const hostPlayer = useRef<NativeSpeech | null>(null);
  const betweenSentences = useRef<number | undefined>(undefined);
  function narrate(value: boolean) {
    window.clearTimeout(betweenSentences.current);
    if (!narrating || narrating.current === value) return;
    narrating.current = value;
    window.dispatchEvent(new Event('anx:native-narrating'));
  }
  function sentenceEnded(host: NativeSpeech) {
    // Don't lose a whole series of short sentences under the reading clock's
    // five-second threshold. A stall, manual pause or stop ends the interval.
    if (host === hostPlayer.current && narrating?.current) {
      betweenSentences.current = window.setTimeout(() => narrate(false), 500);
    }
  }
  const [sentence, setSentence] = useState('');
  const [sampleText, setSampleText] = useState('在安静的午后，翻开一本喜欢的书。');
  const [compact, setCompact] = useState(false);
  const [audition, setAudition] = useState(false);
  useImperativeHandle(backRef, () => () => {
    if (audition) setAudition(false);
    else {
      stop();
      onClose();
    }
  });
  const [note, setNote] = useState('');
  const [voice, setVoice] = useState(browserVoice);
  const [onlineVoice, setOnlineVoice] = useState<string>();
  const [volume, setVolume] = useState(savedVolume);
  const narration = useSharedPreferences('narration');
  const checkingSpeech = native && !narration.checked;
  const [tone, setPitch] = useState<number>();
  const pitch = tone ?? Number(narration.values.ttsPitch ?? 1);
  function saveNarration(patch: Record<string, number>) {
    void narration.save(patch).catch(() => setNote('未能保存朗读设置，请检查云库连接。'));
  }
  const [speed, setSpeed] = useState<number>();
  const [browser, setBrowser] = useState(false);
  const [minutes, setMinutes] = useState(0);
  const [remaining, setRemaining] = useState(0);
  const service = useQuery({
    queryKey: ['servicesConfig'],
    enabled: !preview,
    queryFn: () => api.getServicesConfig(),
    retry: false,
  });
  // Snapshot the chosen target while the control is open. A refetch in
  // another tab must not send the next sentence to a different provider.
  const snapshot = useRef<{ tts: TtsServiceConfig; revision?: number }>(undefined);
  if (!snapshot.current && service.data)
    snapshot.current = { tts: service.data.tts, revision: service.data.revision };
  const config = preview ?? snapshot.current?.tts;
  const version = snapshot.current?.revision;
  const local = browser || config?.engine === 'browser';
  const [serviceRejected, setServiceRejected] = useState(false);
  const changedService =
    !preview &&
    !local &&
    (serviceRejected ||
      (!!config &&
        !!service.data &&
        (service.data.revision !== version || JSON.stringify(service.data.tts) !== JSON.stringify(config))));
  const minimum = !local && config?.engine === 'azure' ? 0.5 : 0.25;
  const rate = Math.max(
    minimum,
    speed ?? preview?.speed ?? Number(narration.values.ttsRate ?? config?.speed ?? 1),
  );
  const options = useRef({ rate, pitch, volume, voice, onlineVoice, local, config });
  options.current = { rate, pitch, volume, voice, onlineVoice, local, config };
  const session = useRef<AbortController | null>(null);
  const audio = useRef<HTMLAudioElement | null>(null);
  const speaking = useRef(false);
  const paused = useRef(false);
  const revoked = useRef(false);
  const [cacheBytes, setCacheBytes] = useState(0);
  const [playback] = useState(() => new SpeechPlayback(setCacheBytes));
  const cache = playback.memory;
  useEffect(() => {
    const changed = () => {
      playback.discard();
      cache.setLimit(speechLimit());
      setCacheBytes(cache.bytes);
    };
    const unsubscribe = onReaderStateChange((keys) => {
      if (keys.includes(speechLimitKey())) changed();
      if (keys.includes(systemVoiceKey())) setVoice(browserVoice());
      if (keys.includes(speechKey('volume'))) {
        const value = savedVolume();
        setVolume(value);
        if (audio.current) audio.current.volume = value;
        hostPlayer.current?.volume(value);
      }
    });
    window.addEventListener(speechLimitChanged, changed);
    return () => {
      unsubscribe();
      window.removeEventListener(speechLimitChanged, changed);
    };
  }, [cache]);
  const selected = useRef(initialCfi);
  const last = useRef('');
  const autoplay = useRef(false);
  const playing = state === 'playing';

  function cancel(keepNext = false, replacing = false) {
    paused.current = true;
    if (keepNext) playback.advance();
    else playback.discard();
    if (session.current) bridge?.ttsCancelMove?.();
    if (hostPlayer.current) {
      hostPlayer.current.replacing = replacing;
      hostPlayer.current = null;
      narrate(false);
    }
    session.current?.abort();
    session.current = null;
    audio.current?.pause();
    audio.current = null;
    if (speaking.current) window.speechSynthesis?.cancel();
    speaking.current = false;
  }
  function stop(message = '') {
    cancel();
    setState('idle');
    setMinutes(0);
    setSentence('');
    last.current = '';
    setNote(message);
    void bridge?.ttsStop().catch(() => {});
  }

  useLayoutEffect(() => {
    const navigate = bridge?.onTtsNavigate?.(() => {
      if (session.current || last.current) stop();
    });
    const leave = () => {
      if (session.current || last.current) stop();
      cache.clear();
      setCacheBytes(0);
    };
    const disconnect = () => {
      revoked.current = true;
      leave();
      setNote('云库连接已中断，请重新连接后再朗读。');
    };
    window.addEventListener('pagehide', leave);
    window.addEventListener('anx:native-leave', leave);
    window.addEventListener('anx:cloud-paused', disconnect);
    window.addEventListener('offline', disconnect);
    return () => {
      navigate?.();
      window.removeEventListener('pagehide', leave);
      window.removeEventListener('anx:native-leave', leave);
      window.removeEventListener('anx:cloud-paused', disconnect);
      window.removeEventListener('offline', disconnect);
      if (session.current || last.current) {
        cancel();
        void bridge?.ttsStop().catch(() => {});
      }
      cache.clear();
    };
  }, [bridge, cache]);

  // A new voice or rate must not inherit buffered audio or a request that
  // is already in flight. Changing volume alone is safe during playback.
  const activeVoice = settingsVoice ?? (local ? voice : (onlineVoice ?? config?.voice));
  useLayoutEffect(() => {
    if (changedService) {
      stop('朗读服务已更改，请重新打开朗读。');
      cache.clear();
      setCacheBytes(0);
    } else if (session.current) {
      cancel();
      setState(!preview && last.current ? 'paused' : 'idle');
    }
  }, [
    changedService,
    activeVoice,
    rate,
    pitch,
    local,
    config?.engine,
    config?.baseUrl,
    config?.model,
    config?.instructions,
  ]);

  useEffect(() => {
    if (!minutes) return;
    const end = Date.now() + minutes * 60000;
    const tick = () => {
      const seconds = Math.ceil((end - Date.now()) / 1000);
      if (seconds <= 0) stop('定时已到');
      else setRemaining(seconds);
    };
    tick();
    const timer = window.setInterval(tick, 1000);
    document.addEventListener('visibilitychange', tick);
    return () => {
      window.clearInterval(timer);
      document.removeEventListener('visibilitychange', tick);
    };
  }, [minutes, bridge]);

  useLayoutEffect(() => {
    if (closing && (session.current || last.current)) stop();
  }, [closing]);
  useEffect(() => {
    if (checkingSpeech || closing || !initialCfi || !bridge || !config || autoplay.current) return;
    // Defer one task so React's development mount check cannot start twice.
    const timer = window.setTimeout(() => {
      autoplay.current = true;
      void run('here');
    }, 0);
    return () => window.clearTimeout(timer);
  }, [initialCfi, bridge, config, closing, checkingSpeech]);

  async function speak(text: string, signal: AbortSignal) {
    const { rate, voice, onlineVoice, local, config } = options.current;
    const host = hostPlayer.current;
    if (host) {
      await host.ready();
      if (local) {
        await host.play({ text, voice: settingsVoice ?? voice, rate,
          pitch: options.current.pitch, volume: options.current.volume }, () => narrate(true));
        sentenceEnded(host);
        return;
      }
    }
    if (local) {
      const synth = window.speechSynthesis;
      if (!synth || !window.SpeechSynthesisUtterance) throw new Error('浏览器不支持语音，请检查系统语音服务');
      const available = synth.getVoices();
      const id = settingsVoice ?? voice;
      const chosen = available.find((v) => v.voiceURI === id);
      if (!available.length) throw new Error('尚未找到系统语音，请安装音色后重试');
      const utterance = new SpeechSynthesisUtterance(text);
      if (chosen) {
        utterance.voice = chosen;
        utterance.lang = chosen.lang;
      }
      utterance.rate = rate;
      utterance.pitch = options.current.pitch;
      utterance.volume = options.current.volume;
      speaking.current = true;
      await play(
        signal,
        () => {
          synth.resume();
          synth.speak(utterance);
        },
        utterance,
        narrating,
      );
      speaking.current = false;
      return;
    }
    if (!config) throw new Error('无法读取朗读设置');
    const idVoice = settingsVoice?.trim() ?? (onlineVoice?.trim() || config.voice);
    const pitch = options.current.pitch;
    const describe = (line: string) => speechClip(config, idVoice, rate, pitch, line, version);
    const clip = describe(text);
    const blob = await playback.take(clip, signal);
    if (signal.aborted) return;
    const prepare = () => {
      if (config.engine !== 'openai' || preview || paused.current || signal.aborted || !bridge?.ttsPeekNext)
        return;
      playback.prepare((signal) => bridge.ttsPeekNext!(signal), describe);
    };
    if (host) {
      await host.play({ audio: blob, volume: options.current.volume, rate: clip.clientRate ? rate : 1 },
        () => { narrate(true); prepare(); });
      sentenceEnded(host);
      return;
    }
    const url = URL.createObjectURL(blob);
    const player = new Audio(url);
    audio.current = player;
    player.volume = options.current.volume;
    if (clip.clientRate) player.playbackRate = rate;
    try {
      await play(
        signal,
        () => player.play(),
        player,
        narrating,
        () => {
          if (paused.current && !player.paused) {
            paused.current = false;
            setState('playing');
          }
          prepare();
        },
        () => {
          if (paused.current || signal.aborted) return;
          paused.current = true;
          playback.discard();
          setState('paused');
        },
      );
    } catch (e) {
      if (!signal.aborted) {
        cache.delete(clip.id);
        setCacheBytes(cache.bytes);
      }
      throw e;
    } finally {
      if (audio.current === player) audio.current = null;
      URL.revokeObjectURL(url);
    }
  }

  async function run(action: 'here' | 'prev' | 'next' | 'nextSection' | 'prevSection' | 'retry') {
    if (
      closing ||
      checkingSpeech ||
      !bridge ||
      (!config && !local) ||
      changedService ||
      revoked.current ||
      !cloudAvailable() ||
      !navigator.onLine
    )
      return;
    if (native && !local && config) {
      const voiceId = settingsVoice?.trim() ?? (onlineVoice?.trim() || config.voice);
      if (!voiceId.trim()) return setNote('请先配置在线朗读音色');
      if (!config.baseUrl.trim() || (config.engine === 'openai' && !config.model.trim()) ||
          (config.hasApiKey === false && (config.engine === 'azure' || config.engine === 'aliyun' ||
            (config.engine === 'openai' && /^https?:\/\/api\.openai\.com(?:[:/]|$)/i.test(config.baseUrl))))) {
        return setNote('请先配置在线朗读服务');
      }
    }
    cancel(action === 'next', true);
    paused.current = false;
    const controller = new AbortController();
    session.current = controller;
    const { signal } = controller;
    setState('playing');
    setNote('');
    const host = native ? new NativeSpeech(signal, preview ? undefined : (command) => {
      if (signal.aborted) return;
      const controls = mediaHandlers.current;
      if (command === 'stop') controls.stop();
      else if (command === 'nexttrack' || command === 'previoustrack')
        void controls.run(command === 'nexttrack' ? 'next' : 'prev');
      else if ((command === 'pause') !== paused.current) controls.toggle();
    }) : null;
    hostPlayer.current = host;
    try {
      if (host) {
        await host.open();
        await host.ready();
      }
      if (signal.aborted) return;
      let text = preview
        ? sampleText.trim()
        : action === 'retry'
          ? last.current
          : action === 'next'
            ? await bridge.ttsNext(true)
            : action === 'prev'
              ? await bridge.ttsPrev()
              : action === 'prevSection'
                ? await bridge.ttsPrevSection?.()
                : action === 'nextSection'
                  ? await bridge.ttsNextSection?.()
                  : selected.current && bridge.ttsFromCfi
                    ? await bridge.ttsFromCfi(selected.current)
                    : await bridge.ttsHere();
      if (signal.aborted) return;
      selected.current = undefined;
      let read = false;
      while (!signal.aborted && text?.trim()) {
        read = true;
        last.current = text.trim();
        setSentence(last.current);
        await speak(last.current, signal);
        if (signal.aborted) return;
        playback.advance();
        text = await bridge.ttsNext(true);
      }
      if (!signal.aborted) {
        if (read) setMinutes(0);
        setState(!read && last.current ? 'paused' : 'idle');
        setNote(read ? '已读完' : action === 'here' ? '当前位置没有可朗读正文' : '已到边界');
      }
    } catch (e) {
      if (signal.aborted) return;
      if (!preview && e instanceof ApiError && ['tts_changed', 'services_changed'].includes(e.code)) {
        setServiceRejected(true);
        void service.refetch();
        return;
      }
      setState(last.current ? 'retry' : 'idle');
      setNote(e instanceof ApiError ? e.message : e instanceof Error ? e.message : '朗读失败，请重试');
    } finally {
      host?.close();
      if (session.current === controller) {
        if (host) narrate(false);
        hostPlayer.current = null;
        playback.discard();
        session.current = null;
      }
    }
  }

  function toggle() {
    if (hostPlayer.current) {
      paused.current = !paused.current;
      if (paused.current) narrate(false);
      hostPlayer.current.pause(paused.current);
      setState(paused.current ? 'paused' : 'playing');
      return;
    }
    if (playing) {
      paused.current = true;
      playback.discard();
      if (narrating) narrating.current = false;
      if (audio.current && !audio.current.ended) audio.current.pause();
      else if (speaking.current) window.speechSynthesis.pause();
      else cancel();
      setState('paused');
    } else if (state === 'paused' && audio.current) {
      paused.current = false;
      const player = audio.current;
      setState('playing');
      void player.play().catch(() => {
        if (player === audio.current) {
          cancel();
          setNote('请检查播放权限后重试');
          setState('retry');
        }
      });
    } else if (state === 'paused' && speaking.current) {
      window.speechSynthesis.resume();
      setState('playing');
    } else {
      void run(state !== 'idle' && last.current ? 'retry' : 'here');
    }
  }
  // Let supported system media controls follow the current reader only.
  const mediaHandlers = useRef({ toggle, run, stop, playing });
  mediaHandlers.current = { toggle, run, stop, playing };
  useEffect(() => {
    const media = navigator.mediaSession;
    if (native || preview || audition || !media || state === 'idle') return;
    const actions = {
      play: () => {
        if (!mediaHandlers.current.playing) mediaHandlers.current.toggle();
      },
      pause: () => {
        if (mediaHandlers.current.playing) mediaHandlers.current.toggle();
      },
      stop: () => mediaHandlers.current.stop(),
      previoustrack: () => void mediaHandlers.current.run('prev'),
      nexttrack: () => void mediaHandlers.current.run('next'),
    };
    media.playbackState = playing ? 'playing' : 'paused';
    const keys = Object.keys(actions) as (keyof typeof actions)[];
    for (const key of keys) {
      try {
        media.setActionHandler(key, actions[key]);
      } catch {
        /* Unsupported action. */
      }
    }
    return () => {
      media.playbackState = 'none';
      for (const key of keys) {
        try {
          media.setActionHandler(key, null);
        } catch {
          /* Unsupported action. */
        }
      }
    };
  }, [state, preview, playing, audition, native]);
  const status = note || (checkingSpeech ? narration.failed ? '无法读取云端朗读设置，请重新打开' : '正在读取云端朗读设置…' : '');
  if (preview)
    return (
      <div className="flex flex-wrap items-center gap-2">
        <label className="w-full">
          试听文本
          <input
            className="anx-field"
            value={sampleText}
            maxLength={500}
            disabled={playing}
            onChange={(e) => {
              setSampleText(e.target.value);
              setNote('');
            }}
          />
        </label>
        {settingsVoice === undefined && (
          <SpeechVoicePicker
            preview
            engine={preview.engine}
            disabled={playing}
            value={local ? voice : (onlineVoice ?? preview.voice)}
            onChange={local ? setVoice : setOnlineVoice}
          />
        )}
        <button
          type="button"
          className="rounded-full border px-3 py-1.5"
          disabled={
            !playing &&
            (checkingSpeech || !sampleText.trim() || (!local && !(settingsVoice ?? onlineVoice ?? preview.voice).trim()))
          }
          data-testid="settings-preview-tts"
          onClick={() => (playing ? stop() : void run('here'))}
        >
          {playing ? '停止试听' : '试听'}
        </button>
        <span role="status">{status || (local ? '' : '仅将试听文本发送至已保存的服务。')}</span>
      </div>
    );
  const motion = {
    inert: closing,
    'data-speech-bar': section === '页' ? 'pdf' : 'epub',
    'data-closing': closing || undefined,
  };
  if (audition && config)
    return (
      <div
        {...motion}
        className="anx-panel fixed bottom-16 left-1/2 z-40 max-h-[75dvh] w-[94vw] max-w-lg -translate-x-1/2 overflow-auto p-3 text-sm shadow-2xl"
      >
        <div className="mb-2 flex items-center justify-between">
          <button title="返回朗读" className="underline" onClick={() => setAudition(false)}>
            返回朗读
          </button>
          {minutes > 0 && <span>剩 {Math.ceil(remaining / 60)} 分</span>}
        </div>
        <SpeechPreview
          closing={closing}
          config={{
            ...config,
            engine: local ? 'browser' : config.engine,
            voice: onlineVoice ?? config.voice,
            speed: rate,
          }}
        />
      </div>
    );
  if (compact)
    return (
      <div
        {...motion}
        className="anx-panel fixed bottom-16 right-3 z-40 flex max-w-[94vw] items-center gap-2 rounded-full p-2 text-sm shadow-lg"
      >
        <button title="展开朗读" onClick={() => setCompact(false)} className="max-w-[52vw] truncate px-2">
          {note || (minutes ? '剩 ' + Math.ceil(remaining / 60) + ' 分' : '朗读')}
        </button>
        <button title={playing ? '暂停' : '继续'} onClick={toggle} className="p-1">
          {playing ? <Pause size={17} /> : <Play size={17} />}
        </button>
        <button
          title="关闭朗读"
          onClick={() => {
            stop();
            onClose();
          }}
          className="p-1"
        >
          <X size={17} />
        </button>
      </div>
    );
  const disabled = checkingSpeech || !bridge || (!local && !config) || changedService || revoked.current;
  const button =
    'flex h-9 min-w-8 items-center justify-center rounded-xl hover:opacity-70 disabled:opacity-40';
  const field = 'rounded-lg bg-[var(--anx-surface)] p-1.5';
  return (
    <div
      {...motion}
      data-testid="tts-control-bar"
      className="anx-panel fixed bottom-16 left-1/2 z-40 max-h-[75dvh] w-[94vw] max-w-2xl -translate-x-1/2 overflow-auto p-3 shadow-2xl"
    >
      <div className="flex items-center justify-between gap-2 text-sm">
        <select
          aria-label="朗读引擎"
          className={field}
          value={local ? 'browser' : 'online'}
          onChange={(e) => {
            cancel();
            setState(last.current ? 'paused' : 'idle');
            setNote('');
            setBrowser(e.target.value === 'browser');
          }}
        >
          {config?.engine !== 'browser' && (
            <option value="online" disabled={!config}>
              {config ? '在线朗读 · ' + config.engine : service.isError ? '设置加载失败' : '读取设置中…'}
            </option>
          )}
          <option value="browser">{native ? '系统语音' : '浏览器语音'}</option>
        </select>
        <span role="status" className="min-w-0 break-words text-xs">
          {status}
        </span>
        <button title="收起朗读" className={button} onClick={() => setCompact(true)}>
          <ChevronDown size={17} />
        </button>
        <button
          title="关闭朗读"
          onClick={() => {
            stop();
            onClose();
          }}
          className={button}
        >
          <X size={17} />
        </button>
      </div>
      {(!local || cacheBytes > 0) && (
        <div className="flex flex-wrap items-center justify-between gap-1 text-xs">
          <span>本次音频 · {Math.ceil(cacheBytes / 1024)} KiB</span>
          <button
            className="rounded-lg border px-2 py-1 disabled:opacity-40"
            data-testid="tts-clear-memory-btn"
            disabled={!cacheBytes && !playing}
            onClick={() => {
              if (!confirm('清除本次朗读的音频缓存？当前句可继续播放，再次合成可能产生费用。')) return;
              playback.discard();
              cache.clear();
              setCacheBytes(0);
              setNote('已清除本次音频缓存，当前句可继续播放。');
            }}
          >
            清除本次音频缓存
          </button>
        </div>
      )}
      {sentence && (
        <div
          data-testid="tts-current-sentence"
          className="mt-1 max-h-20 overflow-auto rounded-xl bg-[var(--anx-surface)] p-2 text-sm"
        >
          {sentence}
        </div>
      )}
      <div className="my-2 flex items-center justify-center gap-1">
        {bridge?.ttsPrevSection && (
          <button
            className={button}
            disabled={disabled}
            title={'上一' + section}
            onClick={() => void run('prevSection')}
          >
            <ChevronFirst size={17} />
          </button>
        )}
        <button
          className={button}
          disabled={disabled}
          title="上一句"
          data-testid="tts-prev-btn"
          onClick={() => void run('prev')}
        >
          <SkipBack size={16} />
        </button>
        <button
          disabled={disabled}
          className={button + ' gap-1 bg-[var(--anx-primary)] px-3 text-sm text-[var(--anx-on-primary)]'}
          data-testid="tts-play-btn"
          onClick={toggle}
        >
          {playing ? <Pause size={15} /> : <Play size={15} />}
          {playing ? '暂停' : state === 'paused' ? '继续' : state === 'retry' ? '重试本句' : '开始朗读'}
        </button>
        <button
          className={button}
          disabled={disabled}
          title="下一句"
          data-testid="tts-next-btn"
          onClick={() => void run('next')}
        >
          <SkipForward size={16} />
        </button>
        {bridge?.ttsNextSection && (
          <button
            className={button}
            disabled={disabled}
            title={'下一' + section}
            onClick={() => void run('nextSection')}
          >
            <ChevronLast size={17} />
          </button>
        )}
        <button className={button} data-testid="tts-stop-btn" title="停止" onClick={() => stop()}>
          <Square size={15} />
        </button>
      </div>
      <div className="flex flex-wrap items-center justify-center gap-2 text-xs">
        <label>
          语速{' '}
          <select
            aria-label="语速"
            className={field}
            value={rate}
            onChange={(e) => {
              const next = Number(e.target.value);
              setSpeed(next);
              saveNarration({ ttsRate: next });
            }}
          >
            {Array.from(new Set([...Array.from({ length: 36 }, (_, i) => (5 + i) / 20), rate]))
              .filter((v) => v >= minimum)
              .sort((a, b) => a - b)
              .map((v) => (
                <option key={v} value={v}>
                  {v}×
                </option>
              ))}
          </select>
        </label>
        <label className="flex items-center gap-1">
          音量
          <input
            aria-label="音量"
            className="w-16 accent-[var(--anx-primary)]"
            type="range"
            min="0"
            max="1"
            step="0.05"
            value={volume}
            onChange={(e) => {
              const value = Number(e.target.value);
              cloudState.setItem(speechKey('volume'), String(value));
              setVolume(value);
              if (audio.current) audio.current.volume = value;
              hostPlayer.current?.volume(value);
            }}
          />
        </label>
        {(local || config?.engine === 'azure' || config?.engine === 'aliyun') && (
          <label className="flex items-center gap-1">
            音调
            <input
              type="range"
              min="0.5"
              max="2"
              step="0.1"
              value={pitch}
              aria-label="音调"
              className="w-16 accent-[var(--anx-primary)]"
              onChange={(e) => setPitch(Number(e.target.value))}
              onKeyUp={() => saveNarration({ ttsPitch: pitch })}
              onPointerUp={() => saveNarration({ ttsPitch: pitch })}
            />
          </label>
        )}
        {(local || config) && (
          <SpeechVoicePicker
            compact
            key={local ? 'browser' : config?.engine}
            engine={local ? 'browser' : config!.engine}
            value={local ? voice : (onlineVoice ?? config?.voice ?? '')}
            onChange={(id) => {
              if (local) {
                setVoice(id);
                saveBrowserVoice(id);
              } else setOnlineVoice(id);
            }}
          />
        )}
        {config && (
          <button
            title="试听音色"
            className={button}
            onClick={() => {
              cancel();
              if (last.current) setState('paused');
              else setState('idle');
              setAudition(true);
            }}
          >
            试听
          </button>
        )}
        <label className="flex items-center gap-1">
          <Timer size={15} />
          <select
            aria-label="定时停止"
            className={field}
            value={minutes}
            onChange={(e) => setMinutes(Number(e.target.value))}
          >
            <option value={0}>不定时</option>
            {Array.from({ length: 60 }, (_, i) => i + 1).map((m) => (
              <option key={m} value={m}>
                {m} 分钟
              </option>
            ))}
          </select>
          {minutes > 0 && <span>剩 {Math.ceil(remaining / 60)} 分</span>}
        </label>
      </div>
    </div>
  );
}

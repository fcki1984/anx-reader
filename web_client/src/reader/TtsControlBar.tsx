import React, { useCallback, useEffect, useRef, useState } from 'react';
import { useQuery } from '@tanstack/react-query';
import {
  Pause,
  Play,
  SkipBack,
  SkipForward,
  Square,
  Timer,
  Volume2,
  X,
} from 'lucide-react';
import { api, ApiError } from '../api/client';
import type { FoliateBridge } from './foliateBridge';

interface TtsControlBarProps {
  bridge: FoliateBridge | null;
  onClose: () => void;
}

/**
 * Floating TTS Read-Aloud player driving zero-fork `assets/foliate-js/src/tts.js`
 * sentence-by-sentence highlighting across pages and chapters, with dual
 * Online TTS (`/api/tts/synthesize`) and Browser SpeechSynthesis support.
 */
export function TtsControlBar({ bridge, onClose }: TtsControlBarProps) {
  const [playing, setPlaying] = useState(false);
  const [paused, setPaused] = useState(false);
  const [currentSentence, setCurrentSentence] = useState('');
  const [rate, setRate] = useState(1.0);
  const [volume, setVolume] = useState(1.0);
  const [sleepMinutes, setSleepMinutes] = useState<number>(0);
  const [sleepRemainingSec, setSleepRemainingSec] = useState<number>(0);
  const [statusNote, setStatusNote] = useState<string>('');
  const [voices, setVoices] = useState<SpeechSynthesisVoice[]>([]);
  const [selectedVoiceUri, setSelectedVoiceUri] = useState('');

  const servicesQuery = useQuery({
    queryKey: ['servicesConfig'],
    queryFn: () => api.getServicesConfig(),
  });
  const ttsEngine = servicesQuery.data?.tts?.engine ?? 'browser';

  const runIdRef = useRef(0);
  const audioRef = useRef<HTMLAudioElement | null>(null);
  const objectUrlRef = useRef<string | null>(null);
  const playingRef = useRef(false);
  const rateRef = useRef(rate);
  const volumeRef = useRef(volume);
  const voiceUriRef = useRef(selectedVoiceUri);
  rateRef.current = rate;
  volumeRef.current = volume;
  voiceUriRef.current = selectedVoiceUri;

  useEffect(() => {
    if (typeof window === 'undefined' || !('speechSynthesis' in window)) return;
    const loadVoices = () => {
      const list = window.speechSynthesis.getVoices();
      setVoices(list);
      if (!voiceUriRef.current && list.length > 0) {
        const zh = list.find((v) => v.lang.toLowerCase().startsWith('zh'));
        setSelectedVoiceUri((zh ?? list[0]).voiceURI);
      }
    };
    loadVoices();
    window.speechSynthesis.addEventListener?.('voiceschanged', loadVoices);
    return () => {
      window.speechSynthesis.removeEventListener?.('voiceschanged', loadVoices);
    };
  }, []);

  const cleanupAudio = useCallback(() => {
    if (audioRef.current) {
      audioRef.current.pause();
      audioRef.current.src = '';
      audioRef.current = null;
    }
    if (objectUrlRef.current) {
      URL.revokeObjectURL(objectUrlRef.current);
      objectUrlRef.current = null;
    }
    if (typeof window !== 'undefined' && 'speechSynthesis' in window) {
      window.speechSynthesis.cancel();
    }
  }, []);

  const stopAll = useCallback(
    async (keepBar = true) => {
      runIdRef.current++;
      playingRef.current = false;
      setPlaying(false);
      setPaused(false);
      cleanupAudio();
      try {
        await bridge?.ttsStop();
      } catch {
        // ignore if frame unmounted
      }
      if (!keepBar) onClose();
    },
    [bridge, cleanupAudio, onClose],
  );

  // Clean up on unmount
  useEffect(() => {
    return () => {
      runIdRef.current++;
      playingRef.current = false;
      cleanupAudio();
      void bridge?.ttsStop().catch(() => {});
    };
  }, [bridge, cleanupAudio]);

  // Sleep countdown
  useEffect(() => {
    if (sleepMinutes <= 0) {
      setSleepRemainingSec(0);
      return;
    }
    setSleepRemainingSec(sleepMinutes * 60);
    const id = window.setInterval(() => {
      setSleepRemainingSec((prev) => {
        if (prev <= 1) {
          window.clearInterval(id);
          setSleepMinutes(0);
          void stopAll(true);
          return 0;
        }
        return prev - 1;
      });
    }, 1000);
    return () => window.clearInterval(id);
  }, [sleepMinutes, stopAll]);

  const speakSingleSentence = useCallback(
    async (text: string, runId: number): Promise<boolean> => {
      const cleaned = text.trim();
      if (!cleaned) return true;
      setCurrentSentence(cleaned);

      // 1. Try Online TTS proxy when enabled
      if (ttsEngine !== 'browser') {
        try {
          setStatusNote('在线 TTS');
          const blob = await api.synthesizeTts({
            text: cleaned,
            speed: rateRef.current,
          });
          if (runId !== runIdRef.current) return false;
          const url = URL.createObjectURL(blob);
          objectUrlRef.current = url;
          const audio = new Audio(url);
          audio.volume = volumeRef.current;
          audioRef.current = audio;

          return await new Promise<boolean>((resolve) => {
            let done = false;
            const finish = (ok: boolean) => {
              if (done) return;
              done = true;
              if (objectUrlRef.current === url) {
                URL.revokeObjectURL(url);
                objectUrlRef.current = null;
              }
              resolve(ok);
            };
            audio.onended = () => finish(runId === runIdRef.current);
            audio.onerror = () => finish(runId === runIdRef.current);
            void audio.play().catch(() => {
              // Headless browser or autoplay restriction: wait briefly so highlight remains visible
              setStatusNote('在线音频就绪（静音自动续播）');
              window.setTimeout(() => finish(runId === runIdRef.current), 600);
            });
          });
        } catch (err) {
          if (err instanceof ApiError && err.code === 'browser_tts_only') {
            // Fall through to browser TTS
          } else {
            setStatusNote(`在线 TTS 回退浏览器语音`);
          }
        }
      }

      // 2. Browser SpeechSynthesis
      if (typeof window !== 'undefined' && 'speechSynthesis' in window) {
        setStatusNote('浏览器语音');
        return await new Promise<boolean>((resolve) => {
          let settled = false;
          const done = (ok: boolean) => {
            if (settled) return;
            settled = true;
            resolve(ok);
          };
          const utter = new SpeechSynthesisUtterance(cleaned);
          utter.rate = rateRef.current;
          utter.volume = volumeRef.current;
          const chosen = voices.find((v) => v.voiceURI === voiceUriRef.current);
          if (chosen) utter.voice = chosen;
          utter.onend = () => done(runId === runIdRef.current);
          utter.onerror = () => done(runId === runIdRef.current);
          window.speechSynthesis.cancel();
          window.speechSynthesis.speak(utter);

          // Safety fallback in headless browsers where speechSynthesis has no OS voices
          if (window.speechSynthesis.getVoices().length === 0) {
            window.setTimeout(() => done(runId === runIdRef.current), 1200);
          }
        });
      }

      setStatusNote('当前浏览器不支持语音合成');
      await new Promise((r) => window.setTimeout(r, 900));
      return runId === runIdRef.current;
    },
    [ttsEngine, voices],
  );

  const runLoop = useCallback(
    async (initialText: string) => {
      const myRun = ++runIdRef.current;
      playingRef.current = true;
      setPlaying(true);
      setPaused(false);

      let text = initialText;
      while (myRun === runIdRef.current && playingRef.current && text && text.trim()) {
        const cont = await speakSingleSentence(text, myRun);
        if (!cont || myRun !== runIdRef.current || !playingRef.current) break;
        try {
          text = (await bridge?.ttsNext(true)) ?? '';
        } catch {
          break;
        }
      }

      if (myRun === runIdRef.current) {
        playingRef.current = false;
        setPlaying(false);
      }
    },
    [bridge, speakSingleSentence],
  );

  const handlePlayPause = async () => {
    if (!bridge) return;
    if (playing && !paused) {
      // Pause
      setPaused(true);
      playingRef.current = false;
      if (audioRef.current) audioRef.current.pause();
      if ('speechSynthesis' in window) window.speechSynthesis.pause();
      return;
    }
    if (paused) {
      // Resume
      setPaused(false);
      playingRef.current = true;
      if (audioRef.current) {
        void audioRef.current.play();
        return;
      }
      if ('speechSynthesis' in window && window.speechSynthesis.paused) {
        window.speechSynthesis.resume();
        return;
      }
    }
    try {
      const first = (await bridge.ttsHere()) ?? '';
      if (!first.trim()) {
        setStatusNote('当前页无可朗读正文');
        return;
      }
      void runLoop(first);
    } catch (err) {
      setStatusNote(String(err));
    }
  };

  const handleStep = async (dir: 'prev' | 'next') => {
    if (!bridge) return;
    cleanupAudio();
    try {
      const text = dir === 'prev' ? await bridge.ttsPrev() : await bridge.ttsNext(true);
      if (text && text.trim()) {
        void runLoop(text);
      }
    } catch (err) {
      setStatusNote(String(err));
    }
  };

  return (
    <div
      data-testid="tts-control-bar"
      className="anx-panel fixed bottom-16 left-1/2 z-40 w-[92vw] max-w-2xl -translate-x-1/2 p-3.5 shadow-2xl"
    >
      <div className="flex items-center justify-between gap-2">
        <div className="flex min-w-0 items-center gap-2">
          <Volume2 size={16} style={{ color: 'var(--anx-primary)' }} />
          <span className="font-semibold text-[13.5px]">朗读控制</span>
          <span
            className="rounded-full px-2 py-0.5 text-[11px]"
            style={{
              backgroundColor: 'var(--anx-primary-container)',
              color: 'var(--anx-on-primary-container)',
            }}
          >
            {statusNote || (ttsEngine === 'browser' ? '浏览器语音' : '在线 TTS')}
          </span>
          {sleepRemainingSec > 0 && (
            <span className="text-[11.5px] opacity-70">
              定时 {Math.ceil(sleepRemainingSec / 60)}分
            </span>
          )}
        </div>
        <button
          type="button"
          onClick={() => void stopAll(false)}
          className="rounded-lg p-1 opacity-70 hover:opacity-100"
          title="关闭朗读"
        >
          <X size={16} />
        </button>
      </div>

      {currentSentence && (
        <div
          data-testid="tts-current-sentence"
          className="mt-2 line-clamp-2 rounded-xl px-3 py-1.5 text-[12.5px] leading-relaxed"
          style={{ backgroundColor: 'var(--anx-surface)' }}
        >
          {currentSentence}
        </div>
      )}

      <div className="mt-3 flex flex-wrap items-center justify-between gap-2">
        {/* Transport buttons */}
        <div className="flex items-center gap-1.5">
          <button
            type="button"
            data-testid="tts-prev-btn"
            onClick={() => void handleStep('prev')}
            className="flex h-9 w-9 items-center justify-center rounded-xl border hover:opacity-80"
            style={{ borderColor: 'var(--anx-outline-variant)' }}
            title="上一句"
          >
            <SkipBack size={16} />
          </button>
          <button
            type="button"
            data-testid="tts-play-btn"
            onClick={() => void handlePlayPause()}
            className="flex h-9 items-center gap-1.5 rounded-xl px-4 text-[13px] font-medium"
            style={{
              backgroundColor: 'var(--anx-primary)',
              color: 'var(--anx-on-primary)',
            }}
          >
            {playing && !paused ? <Pause size={15} /> : <Play size={15} />}
            {playing && !paused ? '暂停' : paused ? '继续' : '开始朗读'}
          </button>
          <button
            type="button"
            data-testid="tts-next-btn"
            onClick={() => void handleStep('next')}
            className="flex h-9 w-9 items-center justify-center rounded-xl border hover:opacity-80"
            style={{ borderColor: 'var(--anx-outline-variant)' }}
            title="下一句"
          >
            <SkipForward size={16} />
          </button>
          <button
            type="button"
            data-testid="tts-stop-btn"
            onClick={() => void stopAll(true)}
            className="flex h-9 w-9 items-center justify-center rounded-xl border hover:opacity-80"
            style={{ borderColor: 'var(--anx-outline-variant)' }}
            title="停止"
          >
            <Square size={14} />
          </button>
        </div>

        {/* Speed, Volume, Voice & Timer */}
        <div className="flex flex-wrap items-center gap-2 text-[12px]">
          <label className="flex items-center gap-1">
            <span className="opacity-70">语速</span>
            <select
              value={rate}
              onChange={(e) => setRate(Number(e.target.value))}
              className="rounded-lg border px-1.5 py-1 outline-none"
              style={{
                backgroundColor: 'var(--anx-surface)',
                borderColor: 'var(--anx-outline-variant)',
              }}
            >
              {[0.75, 0.9, 1.0, 1.15, 1.3, 1.5, 1.75, 2.0].map((v) => (
                <option key={v} value={v}>
                  {v}x
                </option>
              ))}
            </select>
          </label>

          <label className="flex items-center gap-1">
            <span className="opacity-70">音量</span>
            <input
              type="range"
              min={0}
              max={1}
              step={0.1}
              value={volume}
              onChange={(e) => setVolume(Number(e.target.value))}
              className="w-16 accent-[var(--anx-primary)]"
            />
          </label>

          {ttsEngine === 'browser' && voices.length > 0 && (
            <select
              value={selectedVoiceUri}
              onChange={(e) => setSelectedVoiceUri(e.target.value)}
              className="max-w-[140px] rounded-lg border px-1.5 py-1 outline-none"
              style={{
                backgroundColor: 'var(--anx-surface)',
                borderColor: 'var(--anx-outline-variant)',
              }}
            >
              {voices.slice(0, 20).map((v) => (
                <option key={v.voiceURI} value={v.voiceURI}>
                  {v.name} ({v.lang})
                </option>
              ))}
            </select>
          )}

          <label className="flex items-center gap-1">
            <Timer size={13} className="opacity-70" />
            <select
              value={sleepMinutes}
              onChange={(e) => setSleepMinutes(Number(e.target.value))}
              className="rounded-lg border px-1.5 py-1 outline-none"
              style={{
                backgroundColor: 'var(--anx-surface)',
                borderColor: 'var(--anx-outline-variant)',
              }}
            >
              <option value={0}>不定时</option>
              <option value={15}>15 分钟</option>
              <option value={30}>30 分钟</option>
              <option value={60}>60 分钟</option>
            </select>
          </label>
        </div>
      </div>
    </div>
  );
}

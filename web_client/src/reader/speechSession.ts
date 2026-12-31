import { api, libraryStorageKey, requestJson } from '../api/client';
import { cloudState } from '../api/cloudState';
import type { TtsServiceConfig } from '../api/types';
import type { SpeechPlayback } from './speechPlayback';

export const speechKey = (key: 'volume' | 'voice') => libraryStorageKey('speech.' + key);
export const browserVoice = () => cloudState.getItem(speechKey('voice')) ?? '';
export const saveBrowserVoice = (voice: string) => cloudState.setItem(speechKey('voice'), voice);
export const systemVoiceKey = () => speechKey('voice');
export function savedVolume() {
  const value = Number(cloudState.getItem(speechKey('volume')) ?? 1);
  return Number.isFinite(value) && value >= 0 && value <= 1 ? value : 1;
}

export type SpeechOptions = {
  config?: TtsServiceConfig;
  version?: number;
  local: boolean;
  voice: string;
  rate: number;
  pitch: number;
  volume: number;
};

export function minimumRate(local: boolean, config?: TtsServiceConfig) {
  return !local && config?.engine === 'azure' ? 0.5 : 0.25;
}

export function speechProblem({ local, config, voice }: SpeechOptions) {
  if (local) return;
  if (!config) return '无法读取朗读设置。';
  if (!voice.trim()) return '请先配置在线朗读音色。';
  if (!config.baseUrl.trim() || (config.engine === 'openai' && !config.model.trim()) ||
      (config.hasApiKey === false && (config.engine === 'azure' || config.engine === 'aliyun' ||
        (config.engine === 'openai' && /^https?:\/\/api\.openai\.com(?:[:/]|$)/i.test(config.baseUrl))))) {
    return '请先配置在线朗读服务。';
  }
}

// Read the saved choices only after a click. Never use a translator's provider,
// the settings form's unsaved draft, or a previous library's configuration.
export async function savedSpeech(signal: AbortSignal): Promise<SpeechOptions> {
  const [{ tts: config, revision }, { values }] = await Promise.all([
    api.getServicesConfig(),
    requestJson<{ values: Record<string, unknown> }>('/api/preferences/values/narration', { signal }),
  ]);
  signal.throwIfAborted();
  if (!config || !values) throw Error('无法读取朗读设置。');
  const local = config.engine === 'browser';
  return {
    config, local, version: revision,
    voice: local ? browserVoice() : (config.voice ?? '').trim(),
    rate: Math.max(minimumRate(local, config), Number(values.ttsRate ?? config.speed ?? 1)),
    pitch: Number(values.ttsPitch ?? 1),
    volume: savedVolume(),
  };
}

type ReaderSpeech = {
  bookKey?: string;
  pause: () => void;
  current: () => { options: SpeechOptions; playback: SpeechPlayback } | undefined;
};

// A reference pane can have a different book. All active players yield the
// speaker, but only the matching book may lend its temporary choices and cache.
const readers = new Set<ReaderSpeech>();
let selection: { controller: AbortController; owner?: ReaderSpeech } | undefined;

export function registerSpeech(reader: ReaderSpeech) {
  readers.add(reader);
  return () => {
    readers.delete(reader);
    if (selection?.owner === reader) stopSelectionSpeech();
  };
}

export function stopSelectionSpeech() {
  selection?.controller.abort();
}

export function claimSelectionSpeech(bookKey: string, controller: AbortController) {
  stopSelectionSpeech();
  selection = { controller };
  controller.signal.addEventListener('abort', () => {
    if (selection?.controller === controller) selection = undefined;
  }, { once: true });
  let current: ReaderSpeech | undefined;
  for (const reader of readers) {
    reader.pause();
    if (reader.bookKey === bookKey) current = reader;
  }
  selection.owner = current;
  return current?.current();
}

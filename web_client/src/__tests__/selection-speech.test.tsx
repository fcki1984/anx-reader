import { act, StrictMode } from 'react';
import { createRoot, type Root } from 'react-dom/client';
import { QueryClient, QueryClientProvider, onlineManager } from '@tanstack/react-query';
import { afterEach, beforeEach, expect, it, vi, type MockInstance } from 'vitest';
import { api, ApiError } from '../api/client';
import { cloudState, resetCloudState } from '../api/cloudState';
import type { CloudServicesConfig, TtsServiceConfig } from '../api/types';
import { SelectionResult } from '../reader/SelectionResult';
import { TtsControlBar } from '../reader/TtsControlBar';
import { PdfTtsControl } from '../reader/PdfTtsControl';
import { saveBrowserVoice, speechKey } from '../reader/speechSession';
import { speechLimitChanged, speechLimitKey } from '../reader/speechMemory';

const translated = 'Just these words.';
vi.mock('../reader/translationPreferences', () => ({
  translateSelection: async (_text: string, _key: string, _active: unknown, p: { onTarget(t: unknown): void }) => {
    p.onTarget({ sourceLang: 'auto', targetLang: 'en-US' });
    return 'unprocessed';
  },
  translationLabel: () => '独立翻译服务',
}));
vi.mock('../reader/displayRules', () => ({
  displayEdits: async () => [[0, 'Just these words.']],
}));
const selected = '第一句。';
const services = (patch: Partial<TtsServiceConfig> = {}, revision = 37) => ({
  revision, tts: {
    engine: 'openai', model: 'test', speed: 1.1, voice: 'saved',
    baseUrl: 'https://speech.invalid/v1', ...patch,
  },
} as CloudServicesConfig);
const clip = () => new Blob(['fixture'], { type: 'audio/wav' });
const bridge = {
  ttsHere: vi.fn(async () => selected),
  ttsNext: vi.fn(async () => '第二句。'),
  ttsPeekNext: vi.fn(async () => '第二句。'),
  ttsPrev: vi.fn(async () => ''),
  ttsStop: vi.fn(async () => {}),
};
const pdf = {
  page: 1, total: 2, onClose: vi.fn(), onHighlight: vi.fn(), goToPage: vi.fn(),
  readPage: vi.fn(async () => ({ text: selected + '第二句。', native: true })),
};
const narrating = { current: false };
const host = document.createElement('main');
const players: HTMLAudioElement[] = [];
const writeText = vi.fn(async (_text: string) => {});
let root: Root, query: QueryClient;
let synth: MockInstance<typeof api.synthesizeTts>;
let saved: MockInstance<typeof api.getServicesConfig>;

beforeEach(() => {
  vi.clearAllMocks();
  vi.stubGlobal('IS_REACT_ACT_ENVIRONMENT', true);
  vi.stubGlobal('fetch', vi.fn(async () => new Response(JSON.stringify({
    values: { ttsRate: 1.35, ttsPitch: 0.8 }, conflicts: [],
  }))));
  Object.defineProperty(navigator, 'clipboard', { configurable: true, value: { writeText } });
  vi.stubGlobal('speechSynthesis', undefined);
  vi.stubGlobal('SpeechSynthesisUtterance', undefined);
  vi.stubGlobal('URL', class extends URL {
    static createObjectURL = vi.fn(() => 'blob:fixture');
    static revokeObjectURL = vi.fn();
  });
  vi.stubGlobal('Audio', function () {
    const player = document.createElement('audio');
    player.play = vi.fn(async () => {});
    player.pause = vi.fn();
    players.push(player);
    return player;
  });
  vi.stubGlobal('confirm', vi.fn(() => true));
  synth = vi.spyOn(api, 'synthesizeTts').mockResolvedValue(clip());
  saved = vi.spyOn(api, 'getServicesConfig').mockResolvedValue(services());
  query = new QueryClient({ defaultOptions: { queries: { retry: false, staleTime: Infinity } } });
  query.setQueryData(['servicesConfig'], services());
  query.setQueryData(['preferences', 'narration'], { values: { ttsRate: 1.35, ttsPitch: .8 }, conflicts: [] });
  root = createRoot(host);
  narrating.current = false;
  cloudState.setItem(speechKey('volume'), '0.4');
});
afterEach(() => {
  act(() => root.unmount());
  query.clear();
  players.length = 0;
  onlineManager.setOnline(true);
  resetCloudState();
  Reflect.deleteProperty(navigator, 'clipboard');
  vi.restoreAllMocks();
  vi.unstubAllGlobals();
});

function show(reader?: 'epub' | 'pdf', bookKey = 'book', source = selected, language?: string) {
  return act(async () => root.render(<StrictMode><QueryClientProvider client={query}>
    {reader === 'epub' && <TtsControlBar bookKey="book" bridge={bridge} language={language} narrating={narrating} onClose={vi.fn()} />}
    {reader === 'pdf' && <PdfTtsControl bookKey="book" {...pdf} narrating={narrating} />}
    <SelectionResult bookKey={bookKey} source={source} context="do not send this" explain={false}
      rules={async () => []} onClose={vi.fn()} />
  </QueryClientProvider></StrictMode>));
}
const button = (name: string) => Array.from(host.querySelectorAll('button'))
  .find(el => el.title === name || el.textContent === name || el.dataset.testid === name)!;
const click = (name: string) => act(async () => button(name).click());
const emit = (event: string, player = players.at(-1)!) => act(async () => {
  player.dispatchEvent(new Event(event));
});
const change = (label: string, value: string) => act(async () => {
  const field = host.querySelector<HTMLInputElement | HTMLSelectElement>('[aria-label="' + label + '"]')!;
  Object.getOwnPropertyDescriptor(Object.getPrototypeOf(field), 'value')!.set!.call(field, value);
  field.dispatchEvent(new Event(field instanceof HTMLSelectElement ? 'change' : 'input', { bubbles: true }));
});

it('sends only the explicitly chosen, displayed text to the saved speech service and reuses bounded memory', async () => {
  await show();
  await click('复制原文');
  await click('复制译文');
  expect(writeText.mock.calls).toEqual([[selected], [translated]]);
  expect(saved).not.toHaveBeenCalled();
  expect(synth).not.toHaveBeenCalled();
  expect(host.textContent).not.toContain('朗读设置');
  await click('试听译文');
  expect(synth).toHaveBeenCalledWith({
    text: translated, speed: 1.35, pitch: .8, voice: 'saved',
    target: { engine: 'openai', model: 'test', baseUrl: 'https://speech.invalid/v1' },
  }, expect.any(AbortSignal), 37);
  expect(players[0].volume).toBe(.4);
  await emit('playing');
  expect(synth).toHaveBeenCalledOnce();
  await click('试听原文');
  expect(players[0].pause).toHaveBeenCalledOnce();
  expect(synth.mock.calls[1][0].text).toBe(selected);
  await click('停止试听');
  expect(players[1].pause).toHaveBeenCalledOnce();
  await click('试听译文');
  expect(synth).toHaveBeenCalledTimes(2);
  await emit('ended');
  expect(button('停止试听')).toBeUndefined();
  cloudState.setItem(speechLimitKey(), '0');
  act(() => { window.dispatchEvent(new Event(speechLimitChanged)); });
  await click('试听译文');
  expect(synth).toHaveBeenCalledTimes(3);
  await click('关闭结果');
  expect(players[3].pause).toHaveBeenCalledOnce();
  expect(URL.revokeObjectURL).toHaveBeenCalledTimes(4);
});

it.each(['epub', 'pdf'] as const)('uses the %s reader overrides, cancels prefetch and resumes the exact sentence manually', async reader => {
  await show(reader);
  await change('在线音色', 'temporary');
  await change('语速', '1.6');
  await change('音量', '0.65');
  await click('tts-play-btn');
  synth.mockImplementationOnce(() => new Promise(() => {}));
  await emit('playing');
  expect(narrating.current).toBe(true);
  expect(synth.mock.calls.map(([p]) => p.text)).toEqual([selected, '第二句。']);
  await click('试听原文');
  expect(saved).not.toHaveBeenCalled();
  expect(synth.mock.calls[1][1]!.aborted).toBe(true);
  expect(players[0].pause).toHaveBeenCalledOnce();
  expect(narrating.current).toBe(false);
  expect(players).toHaveLength(2);
  expect(synth).toHaveBeenCalledTimes(2);
  await click('试听译文');
  await emit('playing');
  expect(players[2].volume).toBe(.65);
  expect(synth.mock.calls[2][0]).toMatchObject({ text: translated, speed: 1.6, voice: 'temporary' });
  expect(narrating.current).toBe(false);
  await emit('ended');
  expect(synth).toHaveBeenCalledTimes(3);
  expect(button('tts-play-btn').textContent).toBe('继续');
  await click('tts-play-btn');
  expect(synth).toHaveBeenCalledTimes(3);
  expect(players).toHaveLength(4);
  expect(host.querySelector('[data-testid=tts-current-sentence]')!.textContent).toBe(selected);
  expect(bridge.ttsStop).not.toHaveBeenCalled();
  expect(bridge.ttsNext).not.toHaveBeenCalled();
  if (reader === 'epub') expect(bridge.ttsHere).toHaveBeenCalledOnce();
  else {
    expect(pdf.readPage).toHaveBeenCalledOnce();
    expect(pdf.goToPage).not.toHaveBeenCalled();
    expect(pdf.onHighlight.mock.calls).toEqual([[{ page: 1, start: 0, end: selected.length }]]);
  }
  await click('试听译文');
  await click('tts-play-btn');
  expect(players[4].pause).toHaveBeenCalledOnce();
  expect(button('停止试听')).toBeUndefined();
});

it('pauses another book but never borrows its temporary voice, model or cached speech', async () => {
  await show('epub', 'reference');
  await change('在线音色', 'book voice');
  await click('tts-play-btn');
  saved.mockResolvedValue(services({ model: 'grok-voice-latest' }, 45));
  await click('试听原文');
  expect(players[0].pause).toHaveBeenCalledOnce();
  expect(synth.mock.calls[1][0]).toMatchObject({ text: selected, speed: 1, voice: 'saved' });
  expect(synth.mock.calls[1][2]).toBe(45);
  expect(players[1].playbackRate).toBe(1.35);
});

it('keeps Azure speed and pitch consistent with the reader even when temporary', async () => {
  query.setQueryData(['servicesConfig'], services({ engine: 'azure' }));
  await show('epub');
  await change('音调', '1.4');
  await change('语速', '1.45');
  await click('试听译文');
  expect(synth.mock.calls[0][0]).toMatchObject({ text: translated, speed: 1.45, pitch: 1.4 });
});

it.each(['换源语言', '换目标语言', '重新翻译', '关闭结果', 'offline', 'pagehide', 'anx:cloud-paused', 'anx:native-leave'])(
  'discards a late response after %s', async event => {
    let finish!: (data: Blob) => void;
    synth.mockImplementationOnce(() => new Promise(resolve => { finish = resolve; }));
    await show();
    await click('试听译文');
    if (event.startsWith('换')) await change('本次' + event.slice(1), 'fr');
    else if (event === '重新翻译' || event === '关闭结果') await click(event);
    else act(() => { window.dispatchEvent(new Event(event)); });
    expect(synth.mock.calls[0][1]!.aborted).toBe(true);
    await act(async () => finish(clip()));
    expect(players).toHaveLength(0);
    expect(button('停止试听')).toBeUndefined();
    expect(host.querySelector('[role=alert]')).toBeNull();
  },
);

it('does not send any text if the source changes while loading settings', async () => {
  let finish!: (data: CloudServicesConfig) => void;
  saved.mockImplementationOnce(() => new Promise(resolve => { finish = resolve; }));
  await show();
  await click('试听原文');
  await show(undefined, 'book', '新句。');
  await act(async () => finish(services()));
  expect(synth).not.toHaveBeenCalled();
});

it('reads long selections sequentially, including non-BMP characters, and never starts another piece after stop', async () => {
  const source = '甲'.repeat(1023) + '𠮷' + '乙'.repeat(1024) + '末句。';
  await show(undefined, 'book', source);
  await click('试听原文');
  await emit('playing');
  expect(synth).toHaveBeenCalledOnce();
  expect(synth.mock.calls[0][0].text).toBe('甲'.repeat(1023));
  await emit('ended');
  expect(synth.mock.calls[1][0].text.startsWith('𠮷')).toBe(true);
  await click('停止试听');
  await emit('ended');
  expect(synth).toHaveBeenCalledTimes(2);
  await click('试听原文');
  await emit('ended');
  await emit('ended');
  await emit('ended');
  expect(synth.mock.calls.map(([p]) => p.text).join('')).toBe(source);
  expect(button('停止试听')).toBeUndefined();
});

it('never silently uses a system voice after an online failure or retries a charge', async () => {
  const speak = vi.fn();
  vi.stubGlobal('speechSynthesis', { speak });
  synth.mockRejectedValueOnce(new ApiError(502, 'tts_upstream_error', '测试音色不可用。'));
  await show();
  await click('试听译文');
  expect(host.querySelector('[role=alert]')!.textContent).toContain('测试音色不可用。');
  expect(host.querySelector('a[href="/settings?section=narration"]')!.textContent).toBe('朗读设置');
  expect(synth).toHaveBeenCalledOnce();
  expect(speak).not.toHaveBeenCalled();
  saved.mockResolvedValue(services({ voice: '' }));
  await click('试听原文');
  expect(host.textContent).toContain('配置在线朗读音色');
  expect(synth).toHaveBeenCalledOnce();
  expect(speak).not.toHaveBeenCalled();
});

it('honors a chosen system voice and reports when it has to use the matching local default', async () => {
  const voices = [
    { lang: 'en_US', voiceURI: 'english', localService: true },
    { lang: 'zh-CN', voiceURI: 'chinese', localService: true },
  ];
  const speak = vi.fn();
  vi.stubGlobal('speechSynthesis', { getVoices: () => voices, speak, cancel: vi.fn() });
  vi.stubGlobal('SpeechSynthesisUtterance', class { constructor(public text: string) {} });
  saved.mockResolvedValue(services({ engine: 'browser' }));
  saveBrowserVoice('english');
  await show();
  await click('试听原文');
  expect(speak.mock.calls[0][0]).toMatchObject({ text: selected, voice: voices[0], rate: 1.35, pitch: .8, volume: .4 });
  await click('停止试听');
  saveBrowserVoice('not-installed');
  await click('试听原文');
  expect(speak.mock.calls[1][0]).toMatchObject({ text: selected, voice: voices[1] });
  expect(host.textContent).toContain('本次使用系统默认音色');
  expect(host.querySelector('a[href="/settings?section=narration"]')).toBeTruthy();
  expect(cloudState.getItem(speechKey('voice'))).toBe('not-installed');
  await click('停止试听');
  voices.length = 0;
  await click('试听译文');
  expect(host.textContent).toContain('未找到对应的本地语音');
  expect(synth).not.toHaveBeenCalled();
});

it('waits for lazy browser voices and ignores a late discovery after stop', async () => {
  const voice = { lang: 'zh-CN', voiceURI: 'local', localService: true };
  const voices: typeof voice[] = [];
  const synth = Object.assign(new EventTarget(), { getVoices: () => voices, speak: vi.fn(), cancel: vi.fn() });
  vi.stubGlobal('speechSynthesis', synth);
  vi.stubGlobal('SpeechSynthesisUtterance', class { constructor(public text: string) {} });
  saved.mockResolvedValue(services({ engine: 'browser' }));
  await show();
  await click('试听原文');
  expect(synth.speak).not.toHaveBeenCalled();
  await click('停止试听');
  await act(async () => { synth.dispatchEvent(new Event('voiceschanged')); });
  expect(synth.speak).not.toHaveBeenCalled();
  await click('试听原文');
  voices.push(voice);
  await act(async () => { synth.dispatchEvent(new Event('voiceschanged')); });
  expect(synth.speak.mock.calls[0][0]).toMatchObject({ text: selected, voice });
  expect(host.querySelector('[role=alert]')).toBeNull();
});

it('stops a borrowed player when the voice or service changes mid-request', async () => {
  await show('epub');
  synth.mockImplementation(() => new Promise(() => {}));
  await click('试听译文');
  await change('在线音色', 'changed');
  expect(synth.mock.calls[0][1]!.aborted).toBe(true);
  await click('试听原文');
  expect(synth.mock.calls[1][0].voice).toBe('changed');
  await act(async () => {
    query.setQueryData(['servicesConfig'], services({ model: 'new' }, 43));
    await new Promise(resolve => setTimeout(resolve, 10));
  });
  expect(synth.mock.calls[1][1]!.aborted).toBe(true);
  await click('试听译文');
  expect(synth).toHaveBeenCalledTimes(2);
  expect(host.textContent).toContain('朗读服务已更改');
});

it('preempts the reader system voice and keeps the selected engine independent from the online default', async () => {
  const voices = [
    { lang: 'zh-CN', voiceURI: 'chinese', localService: true, default: true },
    { lang: 'en-US', voiceURI: 'english', localService: true },
  ];
  const speak = vi.fn();
  const cancel = vi.fn();
  vi.stubGlobal('speechSynthesis', { getVoices: () => voices, speak, cancel, resume: vi.fn() });
  vi.stubGlobal('SpeechSynthesisUtterance', class { constructor(public text: string) {} });
  await show('epub');
  await change('朗读引擎', 'browser');
  await click('tts-play-btn');
  const first = speak.mock.calls[0][0];
  first.onstart();
  expect(narrating.current).toBe(true);
  await click('试听译文');
  expect(cancel).toHaveBeenCalledOnce();
  expect(speak.mock.calls[1][0]).toMatchObject({ text: translated, voice: voices[1], rate: 1.35, pitch: .8 });
  expect(narrating.current).toBe(false);
  await act(async () => { speak.mock.calls[1][0].onend(); });
  expect(button('tts-play-btn').textContent).toBe('继续');
  expect(first.onend).toBeNull();
  expect(bridge.ttsNext).not.toHaveBeenCalled();
  await click('tts-play-btn');
  expect(speak.mock.calls[2][0]).toMatchObject({ text: selected, voice: voices[0] });
  expect(bridge.ttsHere).toHaveBeenCalledOnce();
  expect(saved).not.toHaveBeenCalled();
  expect(synth).not.toHaveBeenCalled();
});

it('keeps narration and selection playback on the actual language and ignores unapplied language edits', async () => {
  const voices = [
    { lang: 'zh-CN', voiceURI: 'chinese', localService: true, default: true },
    { lang: 'en-US', voiceURI: 'english', localService: true },
    { lang: 'fr', voiceURI: 'french', localService: true },
  ];
  const speak = vi.fn();
  vi.stubGlobal('speechSynthesis', { getVoices: () => voices, speak, cancel: vi.fn(), resume: vi.fn() });
  vi.stubGlobal('SpeechSynthesisUtterance', class { constructor(public text: string) {} });
  await show('epub', 'book', selected, 'en-US');
  await change('朗读引擎', 'browser');
  await click('tts-play-btn');
  expect(speak.mock.calls[0][0]).toMatchObject({ lang: 'en-US', voice: voices[1], rate: 1.35, pitch: .8 });
  await change('本次源语言', 'fr');
  await change('本次目标语言', 'fr');
  await click('试听译文');
  expect(speak.mock.calls[1][0]).toMatchObject({ lang: 'en-US', voice: voices[1], rate: 1.35, pitch: .8 });
  await click('试听原文');
  expect(speak.mock.calls[2][0]).toMatchObject({ lang: 'zh-CN', voice: voices[0], rate: 1.35, pitch: .8 });
  expect(synth).not.toHaveBeenCalled();
});

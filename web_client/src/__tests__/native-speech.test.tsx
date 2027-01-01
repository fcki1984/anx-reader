import { ReadingPausedContext, useReadingClock } from '../reader/useReadingClock';
import { act } from 'react';
import { createRoot, type Root } from 'react-dom/client';
import { QueryClient, QueryClientProvider, onlineManager } from '@tanstack/react-query';
import { afterEach, beforeEach, expect, it, vi, type MockInstance } from 'vitest';
import { api } from '../api/client';
import { endCloudVisit, resumeCloud } from '../api/cloudConnection';
import { resetCloudState } from '../api/cloudState';
import { TtsControlBar, SpeechPreview } from '../reader/TtsControlBar';
import { SelectionResult } from '../reader/SelectionResult';

type Command = Record<string, unknown>;
const send = vi.hoisted(() => vi.fn<(command: Command) => Promise<boolean>>());
vi.mock('../nativeHost', () => ({ nativeSpeechCommand: send, useNativeHost: () => true }));
vi.mock('../reader/translationPreferences', () => ({
  translateSelection: async (_text: string, _key: string, _active: unknown, p: {onTarget(t: unknown): void}) => {
    p.onTarget({sourceLang: 'zh', targetLang: 'en'});
    return 'Translated';
  },
  translationLabel: () => 'Test',
}));
const target = document.createElement('main');
const narrating = { current: false };
const reader = {
  ttsHere: vi.fn(async () => '甲。'),
  ttsNext: vi.fn(async () => '乙。'),
  ttsPeekNext: vi.fn(async () => '乙。'),
  ttsPrev: vi.fn(async () => '前。'),
  ttsStop: vi.fn(async () => {}),
};
const config = {
  engine: 'browser' as const, model: 'test', speed: 1, voice: 'sample',
  baseUrl: 'https://speech.invalid/v1',
};
let root: Root, query: QueryClient;
let synth: MockInstance<typeof api.synthesizeTts>;
const commands = (op: string) => send.mock.calls.map(([packet]) => packet).filter(p => p.op === op);
const latest = () => commands('play').at(-1)!;
const fire = (detail: Command) => window.dispatchEvent(new CustomEvent('anx:native-speech', { detail }));
const emit = (event: string, packet = latest()) => act(async () => {
  fire({ event, turn: packet.turn, id: packet.id });
});
const click = (id: string) => act(async () => {
  target.querySelector<HTMLButtonElement>('[data-testid="tts-' + id + '-btn"]')!.click();
});
async function waitClip(count: number) {
  await act(async () => {
    await vi.waitFor(() => expect(commands('play')).toHaveLength(count));
  });
}
async function ready() {
  for (let i = 0; i < 50 && target.textContent?.includes('正在读取云端朗读设置'); i++) {
    await act(async () => { await new Promise(resolve => setTimeout(resolve, 10)); });
  }
  expect(target.textContent).not.toContain('正在读取云端朗读设置');
}
async function mount(engine = 'browser', voice = 'sample') {
  query.setQueryData(['servicesConfig'], { revision: 3, tts: { ...config, engine, voice } });
  query.setQueryData(['preferences', 'narration'], { values: { ttsRate: 1.4, ttsPitch: .8 }, conflicts: [] });
  await act(async () => root.render(
    <QueryClientProvider client={query}><TtsControlBar bookKey="k" bridge={reader} narrating={narrating} onClose={vi.fn()} /></QueryClientProvider>,
  ));
  await ready();
}

beforeEach(() => {
  vi.clearAllMocks();
  vi.stubGlobal('IS_REACT_ACT_ENVIRONMENT', true);
  vi.stubGlobal('fetch', vi.fn(async () => new Response(JSON.stringify({ values: { ttsRate: 1.4, ttsPitch: .8 }, conflicts: [] }))));
  vi.stubGlobal('speechSynthesis', undefined);
  vi.stubGlobal('Audio', vi.fn(() => { throw Error('Must not play twice'); }));
  send.mockImplementation(async ({ op, id }) => {
    if (op === 'voices') fire({ event: 'voices', id, voices: [['zh', '中文', 'zh-CN'], ['en', 'English', 'en-US']] });
    return true;
  });
  vi.spyOn(api, 'getServicesConfig').mockResolvedValue({ tts: config, revision: 3 } as Awaited<ReturnType<typeof api.getServicesConfig>>);
  synth = vi.spyOn(api, 'synthesizeTts').mockResolvedValue(new Blob(['synthetic'], {type: 'audio/mpeg'}));
  query = new QueryClient({ defaultOptions: { queries: { retry: false, staleTime: Infinity } } });
  root = createRoot(target);
  narrating.current = false;
});
afterEach(() => {
  act(() => root.unmount());
  query.clear();
  resetCloudState();
  resumeCloud();
  onlineManager.setOnline(true);
  vi.restoreAllMocks();
  vi.unstubAllGlobals();
});

it('discovers system voices silently and waits for explicit playback without speechSynthesis', async () => {
  await mount();
  expect(target.textContent).toContain('系统语音');
  expect(target.textContent).toContain('中文');
  expect(commands('begin')).toHaveLength(0);
  expect(commands('play')).toHaveLength(0);
  const voice = target.querySelector<HTMLSelectElement>('[aria-label="系统音色"]')!;
  act(() => { voice.value = 'zh'; voice.dispatchEvent(new Event('change', { bubbles: true })); });
  await click('play');
  expect(latest()).toMatchObject({ text: '甲。', voice: 'zh', rate: 1.4, pitch: .8, volume: 1, turn: 1 });
  expect(narrating.current).toBe(false);
  await emit('playing');
  expect(narrating.current).toBe(true);
  await emit('pause');
  expect(commands('pause')).toHaveLength(1);
  expect(narrating.current).toBe(false);
  await emit('play');
  expect(commands('resume')).toHaveLength(1);
  await emit('playing');
  expect(narrating.current).toBe(true);
  const old = latest();
  await emit('ended');
  expect(latest()).toMatchObject({ text: '乙。', turn: 2, id: old.id });
  await emit('ended', old);
  expect(reader.ttsNext).toHaveBeenCalledOnce();
  await emit('previoustrack');
  expect(latest().text).toBe('前。');
  await emit('nexttrack');
  expect(latest().text).toBe('乙。');
  await emit('stop');
  expect(narrating.current).toBe(false);
  expect(reader.ttsStop).toHaveBeenCalledOnce();
  expect(synth).not.toHaveBeenCalled();
});

it('passes only returned bytes and reuses the already paid-for prefetch once', async () => {
  await mount('openai');
  expect(synth).not.toHaveBeenCalled();
  await click('play');
  await waitClip(1);
  expect(latest()).toMatchObject({ bytes: btoa('synthetic'), mime: 'audio/mpeg', rate: 1 });
  expect(latest()).not.toHaveProperty('text');
  expect(latest()).not.toHaveProperty('baseUrl');
  expect(synth).toHaveBeenCalledOnce();
  await emit('playing');
  await emit('playing');
  expect(reader.ttsPeekNext).toHaveBeenCalledOnce();
  expect(synth).toHaveBeenCalledTimes(2);
  await click('play');
  await click('play');
  await emit('ended');
  await waitClip(2);
  expect(synth).toHaveBeenCalledTimes(2);
  expect(reader.ttsNext).toHaveBeenCalledOnce();
  expect(window.Audio).not.toHaveBeenCalled();
});

it('pauses an in-flight response and resumes it without another synthesis', async () => {
  await mount('openai');
  let done!: (blob: Blob) => void;
  synth.mockImplementationOnce(() => new Promise<Blob>(resolve => { done = resolve; }));
  await click('play');
  await click('play');
  await act(async () => {
    done(new Blob(['pending'], {type: 'audio/wav'}));
    await new Promise(resolve => setTimeout(resolve, 20));
  });
  expect(commands('play')).toHaveLength(0);
  await click('play');
  await waitClip(1);
  expect(latest().bytes).toBe(btoa('pending'));
  expect(synth).toHaveBeenCalledOnce();
});

it.each(['anx:native-leave', 'offline', 'pagehide', 'revoke'])('leaves no player or cursor after %s', async event => {
  await mount('openai');
  await click('play');
  await waitClip(1);
  const packet = latest();
  await emit('playing');
  await act(async () => {
    if (event === 'revoke') endCloudVisit();
    else window.dispatchEvent(new Event(event));
  });
  expect(commands('stop')).toHaveLength(1);
  expect(narrating.current).toBe(false);
  await emit('ended', packet);
  await emit('play', packet);
  expect(reader.ttsNext).not.toHaveBeenCalled();
  expect(commands('play')).toHaveLength(1);
});

it('missing online voice does not synthesize or fall back to a local voice', async () => {
  await mount('openai', '');
  await click('play');
  expect(target.textContent).toContain('请先配置在线朗读音色');
  expect(commands('begin')).toHaveLength(0);
  expect(reader.ttsHere).not.toHaveBeenCalled();
  expect(synth).not.toHaveBeenCalled();
  expect(commands('play')).toHaveLength(0);
});

it('failed native media activation never dispatches a billable request', async () => {
  await mount('openai');
  send.mockResolvedValue(false);
  await click('play');
  expect(target.textContent).toContain('无法启动朗读');
  expect(synth).not.toHaveBeenCalled();
  expect(reader.ttsHere).not.toHaveBeenCalled();
});

it('settings audition uses the selected local voice and never claims the book cursor', async () => {
  await act(async () => root.render(
    <QueryClientProvider client={query}><SpeechPreview config={config} settingsVoice="zh" /></QueryClientProvider>,
  ));
  await ready();
  await act(async () => target.querySelector<HTMLButtonElement>('[data-testid=settings-preview-tts]')!.click());
  expect(commands('begin').at(-1)?.preview).toBe(true);
  expect(latest()).toMatchObject({ voice: 'zh', text: '在安静的午后，翻开一本喜欢的书。' });
  await emit('ended');
  expect(commands('stop')).toHaveLength(1);
  expect(synth).not.toHaveBeenCalled();
});

it('selection previews use the original and translation languages and stop on dismissal', async () => {
  await act(async () => root.render(<SelectionResult bookKey="k" source="甲" context="" explain={false}
      rules={async () => []} onClose={vi.fn()} />));
  await act(async () => target.querySelector<HTMLButtonElement>('[title=试听原文]')!.click());
  expect(latest()).toMatchObject({voice: 'zh', text: '甲'});
  await act(async () => target.querySelector<HTMLButtonElement>('[title=试听译文]')!.click());
  expect(latest()).toMatchObject({voice: 'en', text: 'Translated'});
  await act(async () => root.render(null));
  expect(commands('stop')).toHaveLength(2);
  expect(synth).not.toHaveBeenCalled();
});

it('ends active reading between sentences, during a stall and on pause', async () => {
  await mount();
  await click('play');
  await emit('playing');
  expect(narrating.current).toBe(true);
  await emit('ended');
  expect(narrating.current).toBe(false);
  await emit('playing');
  expect(narrating.current).toBe(true);
  await click('play');
  expect(narrating.current).toBe(false);
});

it('does not silently replace the chosen service or retry a failed synthesis', async () => {
  await mount('openai');
  synth.mockRejectedValueOnce(new Error('服务未配置'));
  await click('play');
  expect(target.textContent).toContain('服务未配置');
  expect(synth).toHaveBeenCalledOnce();
  expect(commands('play')).toHaveLength(0);
  expect(commands('voices')).toHaveLength(0);
  await click('play');
  await waitClip(1);
  expect(synth).toHaveBeenCalledTimes(2);
  expect(latest()).not.toHaveProperty('text');
});

it('yields the native session to a selection and resumes only at the same sentence on request', async () => {
  await mount();
  await click('play');
  await emit('playing');
  const extra = document.createElement('main');
  const result = createRoot(extra);
  try {
    await act(async () => result.render(<SelectionResult bookKey="k" source="甲" context="" explain={false}
      rules={async () => []} onClose={vi.fn()} />));
    await act(async () => extra.querySelector<HTMLButtonElement>('[title=试听原文]')!.click());
    expect(commands('begin')).toHaveLength(2);
    expect(commands('begin').at(-1)?.preview).toBe(true);
    expect(commands('stop')).toHaveLength(1);
    expect(narrating.current).toBe(false);
    expect(latest()).toMatchObject({ text: '甲', rate: 1.4, pitch: .8 });
    await emit('ended');
    expect(target.textContent).toContain('继续');
    expect(reader.ttsNext).not.toHaveBeenCalled();
    await click('play');
    expect(latest()).toMatchObject({ text: '甲。' });
    expect(reader.ttsHere).toHaveBeenCalledOnce();
    expect(reader.ttsStop).not.toHaveBeenCalled();
  } finally {
    await act(async () => result.unmount());
  }
});

it('keeps only the active book playback across settings, focus and a hidden native player', async () => {
  let ms = 0, hidden = false;
  vi.spyOn(performance, 'now').mockImplementation(() => ms);
  vi.spyOn(document, 'hasFocus').mockImplementation(() => !hidden);
  vi.spyOn(document, 'hidden', 'get').mockImplementation(() => hidden);
  const added = vi.spyOn(api, 'addReadingTime').mockResolvedValue();
  vi.spyOn(api, 'recordReadingOpen').mockResolvedValue();
  query.setQueryData(['servicesConfig'], { revision: 3, tts: config });
  query.setQueryData(['preferences', 'narration'], { values: {}, conflicts: [] });
  function Reader() {
    useReadingClock('k', true, () => {}, narrating);
    return <TtsControlBar bookKey="k" bridge={reader} narrating={narrating} onClose={vi.fn()} />;
  }
  const cover = async (paused: boolean) => act(async () => root.render(
    <QueryClientProvider client={query}><ReadingPausedContext.Provider value={paused}>
      <Reader />
    </ReadingPausedContext.Provider></QueryClientProvider>,
  ));
  const time = () => added.mock.calls.reduce((sum, [, body]) => sum + body.deltaSeconds, 0);
  await cover(false);
  await ready();
  ms += 6200;
  await click('play');
  await emit('playing');
  ms += 2400;
  await cover(true);
  expect(time()).toBe(8);
  ms += 22000;
  await cover(false);
  expect(narrating.current).toBe(true);
  ms += 700;
  hidden = true;
  document.dispatchEvent(new Event('visibilitychange'));
  ms += 5000;
  await emit('pause');
  expect(time()).toBe(14);
  ms += 70000;
  await emit('play');
  ms += 2000;
  await emit('playing');
  ms += 4000;
  await emit('ended');
  expect(time()).toBe(18);
  expect(added.mock.calls.every(([key]) => key === 'k')).toBe(true);
});

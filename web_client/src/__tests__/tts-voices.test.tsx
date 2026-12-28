import { QueryClient, QueryClientProvider } from '@tanstack/react-query';
import { api } from '../api/client';
import { TtsControlBar } from '../reader/TtsControlBar';
import { readFileSync } from 'node:fs';
import { resolve } from 'node:path';
import { act } from 'react';
import { createRoot } from 'react-dom/client';
import { afterEach, expect, it, vi } from 'vitest';
import { aliyunVoices } from '../reader/aliyunVoices';
import { SpeechVoicePicker } from '../reader/SpeechVoicePicker';

afterEach(() => {
  vi.unstubAllGlobals();
});

it('keeps offline suggestions aligned with the native catalogues, including Cantonese', () => {
  const native = (file: string) => readFileSync(resolve('../lib/service/tts/', file), 'utf8');
  const descriptions = native('aliyun/aliyun_voices.dart').split('TtsVoice(').slice(1);
  expect(aliyunVoices).toEqual(
    descriptions.map((entry) => {
      const field = (name: string) => entry.match(new RegExp(name + ": '([^']*)'"))![1];
      return [
        field('shortName'),
        field('name') + ' · ' + field('description'),
        field('locale').replace('yu e', 'yue'),
      ];
    }),
  );
  expect(new Set(aliyunVoices.map((v) => v[0])).size).toBe(149);
  vi.stubGlobal('IS_REACT_ACT_ENVIRONMENT', true);
  const host = document.createElement('div');
  const root = createRoot(host);
  const change = vi.fn();
  const render = (engine: 'openai' | 'azure' | 'custom') =>
    act(() => root.render(<SpeechVoicePicker engine={engine} value="not-in-the-list" onChange={change} />));
  try {
    render('openai');
    expect(
      Array.from(host.querySelectorAll('option'))
        .slice(1)
        .map((o) => o.value),
    ).toEqual(
      Array.from(
        native('openai_tts_backend.dart').matchAll(
          /TtsVoice\(shortName: '([^']+)', name: '[^']+', locale: 'en-US'/g,
        ),
        (m) => m[1],
      ),
    );
    render('azure');
    expect(host.querySelectorAll('[aria-label="音色语言"] option')).toHaveLength(3);
    render('custom');
    expect(host.querySelector('select')).toBeNull();
    expect(host.querySelector('input')!.value).toBe('not-in-the-list');
    expect(change).not.toHaveBeenCalled();
  } finally {
    act(() => root.unmount());
  }
});

it('keeps the selected system voice across filtering, missing voices and asynchronous discovery', () => {
  vi.stubGlobal('IS_REACT_ACT_ENVIRONMENT', true);
  const voices = [
    { name: 'Sam', voiceURI: 'first', lang: 'en_US', localService: true },
    { name: '小云', voiceURI: 'second', lang: 'zh-CN', localService: false },
    { name: 'No locale', voiceURI: 'unknown', lang: '', localService: true },
  ];
  const synth = Object.assign(new EventTarget(), { getVoices: vi.fn(() => voices.slice(0, 0)) });
  vi.stubGlobal('speechSynthesis', synth);
  const host = document.createElement('div'),
    root = createRoot(host);
  const change = vi.fn();
  const field = (name: string) => host.querySelector<HTMLSelectElement>('[aria-label="' + name + '"]')!;
  try {
    act(() => root.render(<SpeechVoicePicker engine="browser" value="second" onChange={change} />));
    expect(field('系统音色').textContent).toContain('音色不可用');
    synth.getVoices.mockReturnValue(voices);
    act(() => {
      synth.dispatchEvent(new Event('voiceschanged'));
    });
    expect(field('音色语言').textContent).toContain('语言未知');
    expect(field('系统音色').textContent).toContain('在线');
    act(() => {
      field('音色语言').value = 'en-US';
      field('音色语言').dispatchEvent(new Event('change', { bubbles: true }));
    });
    expect(field('系统音色').value).toBe('second');
    expect(field('系统音色').textContent).not.toContain('No locale');
    expect(change).not.toHaveBeenCalled();
    act(() => {
      field('系统音色').value = 'first';
      field('系统音色').dispatchEvent(new Event('change', { bubbles: true }));
    });
    expect(change.mock.calls).toEqual([['first']]);
  } finally {
    act(() => root.unmount());
  }
});

it('marks online narration active only while the audio is actually playing', async () => {
  vi.stubGlobal('IS_REACT_ACT_ENVIRONMENT', true);
  const player = document.createElement('audio');
  player.play = vi.fn(async () => {});
  player.pause = vi.fn();
  vi.stubGlobal('Audio', function () {
    return player;
  });
  vi.stubGlobal(
    'URL',
    class extends URL {
      static createObjectURL() {
        return 'blob:fixture';
      }
      static revokeObjectURL() {}
    },
  );
  vi.stubGlobal(
    'fetch',
    vi.fn(async () => new Response(JSON.stringify({ values: {}, conflicts: [] }))),
  );
  const synth = vi
    .spyOn(api, 'synthesizeTts')
    .mockResolvedValue(new Blob(['fixture'], { type: 'audio/wav' }));
  const query = new QueryClient({ defaultOptions: { queries: { retry: false, staleTime: Infinity } } });
  query.setQueryData(['servicesConfig'], {
    tts: { engine: 'openai', voice: 'alloy', baseUrl: 'https://speech.invalid', model: 'test', speed: 1 },
  });
  const bridge = {
    ttsHere: async () => 'Fixture',
    ttsNext: async () => '',
    ttsPrev: async () => '',
    ttsStop: async () => {},
  };
  const host = document.createElement('div'),
    root = createRoot(host);
  const narrating = { current: false };
  try {
    await act(async () =>
      root.render(
        <QueryClientProvider client={query}>
          <TtsControlBar bridge={bridge} narrating={narrating} onClose={() => {}} />
        </QueryClientProvider>,
      ),
    );
    await act(async () => host.querySelector<HTMLButtonElement>('[data-testid="tts-play-btn"]')!.click());
    expect(player.play).toHaveBeenCalledOnce();
    expect(narrating.current).toBe(false);
    for (const event of ['playing', 'waiting', 'playing', 'pause', 'playing', 'ended']) {
      await act(async () => {
        player.dispatchEvent(new Event(event));
      });
      expect(narrating.current).toBe(event === 'playing');
    }
    player.dispatchEvent(new Event('playing'));
    expect(narrating.current).toBe(false);
  } finally {
    await act(async () => root.unmount());
    query.clear();
    synth.mockRestore();
  }
});

it('accepts media commands while the reader is open, rechecks expiry on return and releases controls', async () => {
  vi.stubGlobal('IS_REACT_ACT_ENVIRONMENT', true);
  const actions = new Map<string, (() => void) | null>();
  const mediaSession = {
    playbackState: 'none',
    setActionHandler: (name: string, handler: (() => void) | null) => actions.set(name, handler),
  };
  Object.defineProperty(navigator, 'mediaSession', { value: mediaSession, configurable: true });
  const synth = {
    resume: vi.fn(),
    pause: vi.fn(),
    cancel: vi.fn(),
    speak: vi.fn(),
    getVoices: () => [{ name: 'Local', lang: 'en-US', voiceURI: 'local', localService: true }],
  };
  vi.stubGlobal('speechSynthesis', synth);
  vi.stubGlobal(
    'SpeechSynthesisUtterance',
    class {
      constructor(public text: string) {}
    },
  );
  const query = new QueryClient({ defaultOptions: { queries: { retry: false, staleTime: Infinity } } });
  query.setQueryData(['servicesConfig'], {
    tts: { engine: 'browser', voice: '', baseUrl: '', model: '', speed: 1 },
  });
  vi.stubGlobal(
    'fetch',
    vi.fn(async () => new Response(JSON.stringify({ values: {}, conflicts: [] }))),
  );
  const bridge = {
    ttsHere: vi.fn(async () => 'First sentence.'),
    ttsNext: vi.fn(async () => 'Next sentence.'),
    ttsPrev: vi.fn(async () => 'Previous.'),
    ttsStop: vi.fn(async () => {}),
  };
  const host = document.createElement('div'),
    root = createRoot(host);
  const now = Date.now();
  const clock = vi.spyOn(Date, 'now').mockReturnValue(now);
  const narrating = { current: false };
  try {
    await act(async () =>
      root.render(
        <QueryClientProvider client={query}>
          <TtsControlBar bridge={bridge} narrating={narrating} onClose={() => {}} />
        </QueryClientProvider>,
      ),
    );
    await act(async () => {
      const select = host.querySelector<HTMLSelectElement>('[aria-label="定时停止"]')!;
      select.value = '5';
      select.dispatchEvent(new Event('change', { bubbles: true }));
      host.querySelector<HTMLButtonElement>('[data-testid="tts-play-btn"]')!.click();
    });
    expect(mediaSession.playbackState).toBe('playing');
    expect(narrating.current).toBe(false);
    const first = synth.speak.mock.calls[0][0];
    first.onstart();
    expect(narrating.current).toBe(true);
    await act(async () => actions.get('pause')!());
    expect(synth.pause).toHaveBeenCalledOnce();
    expect(narrating.current).toBe(false);
    expect(mediaSession.playbackState).toBe('paused');
    await act(async () => actions.get('play')!());
    first.onresume();
    expect(narrating.current).toBe(true);
    await act(async () => actions.get('nexttrack')!());
    expect(narrating.current).toBe(false);
    synth.speak.mock.calls.at(-1)?.[0].onstart();
    expect(narrating.current).toBe(true);
    expect(synth.speak.mock.calls.at(-1)?.[0].text).toBe('Next sentence.');
    clock.mockReturnValue(now + 301000);
    await act(async () => {
      document.dispatchEvent(new Event('visibilitychange'));
    });
    expect(host.textContent).toContain('定时已到');
    expect(narrating.current).toBe(false);
    expect(mediaSession.playbackState).toBe('none');
    expect([...actions.values()].every((h) => h === null)).toBe(true);
    expect(bridge.ttsStop).toHaveBeenCalledOnce();
    expect(synth.speak).toHaveBeenCalledTimes(2);
  } finally {
    clock.mockRestore();
    await act(async () => root.unmount());
    query.clear();
    Reflect.deleteProperty(navigator, 'mediaSession');
  }
});

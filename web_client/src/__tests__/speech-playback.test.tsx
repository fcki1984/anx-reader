import { act } from 'react';
import { createRoot } from 'react-dom/client';
import { QueryClient, QueryClientProvider } from '@tanstack/react-query';
import { afterEach, expect, it, vi } from 'vitest';
import { api, ApiError } from '../api/client';
import { cloudState, resetCloudState } from '../api/cloudState';
import { pdfNarration } from '../reader/PdfTtsControl';
import { FoliateBridge } from '../reader/foliateBridge';
import { TtsControlBar } from '../reader/TtsControlBar';
import { speechLimitChanged, speechLimitKey } from '../reader/speechMemory';

const clip = () => new Blob(['sample'], { type: 'audio/wav' });
const lines = ['江上月。', '山间风。', '海上云。'];
const config = {
  engine: 'openai',
  model: 'test',
  speed: 1,
  voice: 'sage',
  baseUrl: 'https://speech.invalid/v1',
};
let dispose: (() => Promise<void>) | undefined;

afterEach(async () => {
  await dispose?.();
  dispose = undefined;
  resetCloudState();
  vi.restoreAllMocks();
  vi.unstubAllGlobals();
});

async function player(engine = 'openai') {
  vi.stubGlobal('IS_REACT_ACT_ENVIRONMENT', true);
  vi.stubGlobal(
    'fetch',
    vi.fn(async () => new Response(JSON.stringify({ values: {}, conflicts: [] }))),
  );
  vi.stubGlobal('confirm', () => true);
  vi.stubGlobal(
    'URL',
    class extends URL {
      static createObjectURL() {
        return 'blob:fixture';
      }
      static revokeObjectURL() {}
    },
  );
  const players: HTMLAudioElement[] = [];
  vi.stubGlobal('Audio', function () {
    const audio = document.createElement('audio');
    audio.play = vi.fn(async () => {});
    audio.pause = vi.fn();
    players.push(audio);
    return audio;
  });
  const synth = vi.spyOn(api, 'synthesizeTts').mockResolvedValue(clip());
  const query = new QueryClient({ defaultOptions: { queries: { retry: false, staleTime: Infinity } } });
  query.setQueryData(['servicesConfig'], { revision: 11, tts: { ...config, engine } });
  let current = 0;
  let navigate: (() => void) | undefined;
  const bridge = {
    ttsHere: vi.fn(async () => lines[(current = 0)]),
    ttsPeekNext: vi.fn(async (_signal: AbortSignal) => lines[current + 1] ?? ''),
    ttsNext: vi.fn(async () => lines[++current] ?? ''),
    ttsPrev: vi.fn(async () => lines[--current] ?? ''),
    ttsNextSection: vi.fn(async () => lines[(current = 2)]),
    ttsStop: vi.fn(async () => {}),
    onTtsNavigate: (fn: () => void) => {
      navigate = fn;
      return () => {
        navigate = undefined;
      };
    },
  };
  const host = document.createElement('div');
  const root = createRoot(host);
  const render = (closing = false) =>
    act(async () =>
      root.render(
        <QueryClientProvider client={query}>
          <TtsControlBar bridge={bridge} closing={closing} onClose={vi.fn()} />
        </QueryClientProvider>,
      ),
    );
  dispose = async () => {
    await act(async () => root.unmount());
    query.clear();
  };
  await render();
  const click = (id: string) =>
    act(async () => host.querySelector<HTMLButtonElement>('[data-testid="tts-' + id + '-btn"]')!.click());
  const emit = (type: string, index = players.length - 1) =>
    act(async () => {
      players[index].dispatchEvent(new Event(type));
    });
  const select = (name: string, value: string) =>
    act(async () => {
      const field = host.querySelector<HTMLSelectElement>('[aria-label="' + name + '"]')!;
      field.value = value;
      field.dispatchEvent(new Event('change', { bubbles: true }));
    });
  return { host, bridge, synth, click, emit, players, navigate: () => navigate?.(), select, render, query };
}

it('peeks once after playing, reuses a slow request, and advances only on ended', async () => {
  const { host, bridge, synth, click, emit, players } = await player();
  expect(synth).not.toHaveBeenCalled();
  await click('play');
  expect(synth).toHaveBeenCalledOnce();
  expect(bridge.ttsPeekNext).not.toHaveBeenCalled();
  let resolve!: (audio: Blob) => void;
  synth.mockImplementationOnce(
    () =>
      new Promise((done) => {
        resolve = done;
      }),
  );
  for (const event of ['playing', 'waiting', 'playing']) await emit(event);
  expect(bridge.ttsPeekNext).toHaveBeenCalledOnce();
  expect(bridge.ttsNext).not.toHaveBeenCalled();
  expect(host.textContent).toContain(lines[0]);
  expect(synth.mock.calls.map(([p, , version]) => [p.text, version])).toEqual([
    [lines[0], 11],
    [lines[1], 11],
  ]);
  await emit('ended');
  expect(bridge.ttsNext).toHaveBeenCalledOnce();
  expect(synth).toHaveBeenCalledTimes(2);
  expect(players).toHaveLength(1);
  await act(async () => resolve(clip()));
  expect(players).toHaveLength(2);
  expect(synth).toHaveBeenCalledTimes(2);
  await emit('playing');
  expect(synth.mock.calls.map(([p]) => p.text)).toEqual(lines);
  await emit('ended');
  await emit('playing');
  await emit('ended');
  expect(synth).toHaveBeenCalledTimes(3);
  expect(players).toHaveLength(3);
  expect(host.textContent).toContain('已读完');
});

it('reports a rejected preload at its own sentence and retries only after an explicit click', async () => {
  const { host, bridge, synth, click, emit, players } = await player();
  await click('play');
  synth.mockRejectedValueOnce(new Error('模拟服务错误'));
  await emit('playing');
  expect(host.textContent).not.toContain('模拟服务错误');
  await emit('ended');
  expect(host.textContent).toContain('模拟服务错误');
  expect(host.textContent).toContain(lines[1]);
  expect(synth).toHaveBeenCalledTimes(2);
  expect(players).toHaveLength(1);
  await click('play');
  expect(bridge.ttsNext).toHaveBeenCalledOnce();
  expect(synth.mock.calls.map(([p]) => p.text)).toEqual([lines[0], lines[1], lines[1]]);
  expect(players).toHaveLength(2);
});

it.each([
  'pause',
  'stop',
  'closing',
  'leave',
  'navigate',
  'section',
  'cloud',
  'pagehide',
  'rate',
  'voice',
  'service',
  'clear',
  'disable',
])('discards late audio after %s', async (action) => {
  const { host, synth, click, emit, players, navigate, select, render, query } = await player();
  await click('play');
  let resolve!: (audio: Blob) => void;
  synth.mockImplementationOnce(
    () =>
      new Promise((done) => {
        resolve = done;
      }),
  );
  await emit('playing');
  const signal = synth.mock.calls[1][1]!;
  expect(signal.aborted).toBe(false);
  if (action === 'pause') await click('play');
  if (action === 'stop') await click('stop');
  if (action === 'closing') await render(true);
  if (action === 'leave') {
    await dispose?.();
    dispose = undefined;
  }
  if (action === 'navigate') await act(async () => navigate());
  if (action === 'section')
    await act(async () => host.querySelector<HTMLButtonElement>('[title=下一章]')!.click());
  if (action === 'pagehide')
    await act(async () => {
      window.dispatchEvent(new Event('pagehide'));
    });
  if (action === 'cloud')
    await act(async () => {
      window.dispatchEvent(new Event('anx:cloud-paused'));
    });
  if (action === 'rate') await select('语速', '1.25');
  if (action === 'voice') await select('音色示例', 'alloy');
  if (action === 'service')
    await act(async () => {
      query.setQueryData(['servicesConfig'], { revision: 12, tts: { ...config, model: 'new' } });
      await new Promise((resolve) => setTimeout(resolve, 10));
    });
  if (action === 'clear') await click('clear-memory');
  if (action === 'disable')
    await act(async () => {
      cloudState.setItem(speechLimitKey(), '0');
      window.dispatchEvent(new Event(speechLimitChanged));
    });
  expect(signal.aborted).toBe(true);
  await act(async () => resolve(clip()));
  expect(players).toHaveLength(action === 'section' ? 2 : 1);
  expect(synth.mock.calls.map(([p]) => p.text)).toEqual(action === 'section' ? lines : lines.slice(0, 2));
  if (action === 'pause') {
    await click('play');
    await emit('playing');
    expect(synth.mock.calls.map(([p]) => p.text)).toEqual([lines[0], lines[1], lines[1]]);
  }
  if (action === 'rate' || action === 'voice') {
    await click('play');
    expect(synth.mock.calls[2][0]).toMatchObject({
      text: lines[0],
      speed: action === 'rate' ? 1.25 : 1,
      voice: action === 'voice' ? 'alloy' : 'sage',
    });
  }
});

it('promotes only an exact matching request on an explicit Next and cancels it when stopped', async () => {
  const { synth, click, emit, players } = await player();
  await click('play');
  synth.mockImplementationOnce(() => new Promise(() => {}));
  await emit('playing');
  const signal = synth.mock.calls[1][1]!;
  await click('next');
  expect(signal.aborted).toBe(false);
  expect(synth).toHaveBeenCalledTimes(2);
  expect(players).toHaveLength(1);
  await click('stop');
  expect(signal.aborted).toBe(true);
});

it('revalidates text after a correction and never plays the old speculative audio', async () => {
  const { bridge, synth, click, emit, players } = await player();
  await click('play');
  bridge.ttsPeekNext.mockResolvedValueOnce('修订之前。');
  synth.mockImplementationOnce(() => new Promise(() => {}));
  await emit('playing');
  await emit('ended');
  expect(synth.mock.calls[1][1]!.aborted).toBe(true);
  expect(synth.mock.calls.map(([p]) => p.text)).toEqual([lines[0], '修订之前。', lines[1]]);
  expect(players).toHaveLength(2);
});

it.each(['custom', 'azure', 'aliyun', 'disabled'])('does not prefetch for %s', async (engine) => {
  if (engine === 'disabled') cloudState.setItem(speechLimitKey(), '0');
  const { bridge, synth, click, emit } = await player(engine === 'disabled' ? 'openai' : engine);
  await click('play');
  await emit('playing');
  expect(bridge.ttsPeekNext).not.toHaveBeenCalled();
  expect(synth).toHaveBeenCalledOnce();
  await emit('ended');
  expect(synth).toHaveBeenCalledTimes(2);
});

it('peeks across blank PDF pages without moving the highlight and stops a cancelled scan', async () => {
  const goToPage = vi.fn();
  const onHighlight = vi.fn();
  const readPage = vi.fn(async (n: number) => ({
    text: n === 1 ? lines[0] : n === 3 ? lines[1] : '',
    native: true,
  }));
  const cursor = pdfNarration(() => ({
    page: 1,
    total: 25,
    readPage,
    goToPage,
    onHighlight,
    onClose: vi.fn(),
  }));
  expect(await cursor.ttsHere()).toBe(lines[0]);
  const controller = new AbortController();
  const scan = cursor.ttsPeekNext(controller.signal);
  controller.abort();
  expect(await scan).toBe('');
  expect(readPage).toHaveBeenCalledTimes(2);
  expect(await cursor.ttsPeekNext(new AbortController().signal)).toBe(lines[1]);
  expect(goToPage).not.toHaveBeenCalled();
  expect(onHighlight).toHaveBeenCalledOnce();
  expect(await cursor.ttsNext()).toBe(lines[1]);
  expect(goToPage).toHaveBeenCalledWith(3);
  expect(onHighlight).toHaveBeenCalledTimes(2);
});

it('never sends a late passive lookup after the cursor has moved', async () => {
  const { bridge, synth, click, emit } = await player();
  await click('play');
  let done!: (text: string) => void;
  bridge.ttsPeekNext.mockImplementationOnce(
    () =>
      new Promise((resolve) => {
        done = resolve;
      }),
  );
  await emit('playing');
  const signal = bridge.ttsPeekNext.mock.calls[0][0];
  await emit('ended');
  expect(signal.aborted).toBe(true);
  await act(async () => done('旧位置的句子。'));
  expect(synth.mock.calls.map(([p]) => p.text)).toEqual(lines.slice(0, 2));
});

it('blocks repeat requests to a stale service and requires reopening the player', async () => {
  const { synth, click, emit, host } = await player();
  vi.spyOn(api, 'getServicesConfig').mockImplementation(() => new Promise(() => {}));
  await click('play');
  synth.mockRejectedValueOnce(new ApiError(409, 'services_changed', '旧配置失效。'));
  await emit('playing');
  await emit('ended');
  expect(host.textContent).toContain('朗读服务已更改，请重新打开朗读。');
  await click('play');
  expect(synth).toHaveBeenCalledTimes(2);
});

it('cancels the next request when the browser suspends the playing audio', async () => {
  const { synth, click, emit, host } = await player();
  await click('play');
  synth.mockImplementationOnce(() => new Promise(() => {}));
  await emit('playing');
  await emit('pause');
  expect(synth.mock.calls[1][1]!.aborted).toBe(true);
  expect(host.textContent).toContain('继续');
});

it('cancels a slow PDF move without losing the paused sentence', async () => {
  let resume!: (page: string) => void;
  const goToPage = vi.fn();
  const readPage = async (n: number) =>
    n === 1
      ? lines[0]
      : new Promise<string>((done) => {
          resume = done;
        });
  const cursor = pdfNarration(() => ({ page: 1, total: 2, readPage, goToPage, onClose: vi.fn() }));
  expect(await cursor.ttsHere()).toBe(lines[0]);
  const move = cursor.ttsNext();
  cursor.ttsCancelMove();
  resume(lines[1]);
  expect(await move).toBe('');
  expect(goToPage).not.toHaveBeenCalled();
  expect(cursor.accepts(1)).toBe(true);
});

it('inspects just one Foliate sentence and checks an already laid out neighbor only at a live boundary', async () => {
  const bridge = new FoliateBridge(() => null, 'sample', {});
  try {
    const call = vi
      .spyOn(bridge, 'call')
      .mockResolvedValueOnce([{ text: lines[1] }])
      .mockResolvedValueOnce([])
      .mockResolvedValueOnce(lines[2])
      .mockResolvedValueOnce([]);
    const controller = new AbortController();
    expect(await bridge.ttsPeekNext(controller.signal)).toBe(lines[1]);
    expect(call.mock.calls).toEqual([['ttsCollectDetails', 1, false, 1]]);
    expect(await bridge.ttsPeekNext(controller.signal)).toBe(lines[2]);
    expect(call.mock.calls.slice(1)).toEqual([['ttsCollectDetails', 1, false, 1], ['__anxTtsPreparedNext']]);
    const old = bridge.ttsPeekNext(controller.signal);
    controller.abort();
    expect(await old).toBe('');
    expect(call).toHaveBeenCalledTimes(4);
  } finally {
    bridge.dispose();
  }
});

it('does not request a repeated sentence again or navigate early', async () => {
  const { synth, bridge, click, emit, players } = await player();
  bridge.ttsPeekNext.mockResolvedValueOnce(lines[0]);
  bridge.ttsNext.mockResolvedValueOnce(lines[0]);
  await click('play');
  await emit('playing');
  expect(bridge.ttsNext).not.toHaveBeenCalled();
  await emit('ended');
  expect(synth).toHaveBeenCalledOnce();
  expect(players).toHaveLength(2);
});

it('streams an oversized OCR sentence and its lookahead without advancing the cursor between parts', async () => {
  const { host, bridge, synth, click, emit, players } = await player();
  const long = Array.from({ length: 32 }, (_, i) => String(i).padStart(2, '0') + '字'.repeat(1022)).join('') + '终';
  const following = '文'.repeat(1023) + '🙂后';
  bridge.ttsHere.mockResolvedValue(long);
  bridge.ttsPeekNext.mockResolvedValueOnce(following).mockResolvedValue('');
  bridge.ttsNext.mockResolvedValueOnce(following).mockResolvedValue('');
  await click('play');
  for (let i = 0; i < 35; i++) {
    expect(players.length).toBe(i + 1);
    await emit('playing');
    if (i < 32) expect(bridge.ttsPeekNext).not.toHaveBeenCalled();
    expect(bridge.ttsNext).toHaveBeenCalledTimes(i < 33 ? 0 : 1);
    await emit('ended');
  }
  expect(bridge.ttsNext).toHaveBeenCalledTimes(2);
  const sent = synth.mock.calls.map(([p]) => p.text);
  expect(sent).toHaveLength(35);
  expect(sent.every((text) => text.length <= 1024 && !/[\uD800-\uDBFF]$/.test(text))).toBe(true);
  expect(sent.join('')).toEqual(long + following);
  expect(host.textContent).toContain('已读完');
});

it('cancels the next part of a long sentence on navigation', async () => {
  const { navigate, bridge, synth, click, emit, players } = await player();
  bridge.ttsHere.mockResolvedValue('前'.repeat(1024) + '后'.repeat(1024) + '终');
  await click('play');
  await emit('playing');
  expect(synth).toHaveBeenCalledTimes(2);
  await act(async () => navigate());
  await emit('ended');
  expect(synth.mock.calls[1][1]?.aborted).toBe(true);
  expect(bridge.ttsNext).not.toHaveBeenCalled();
  expect(players).toHaveLength(1);
});

it('keeps long reader operations alive until completion or disposal', async () => {
  vi.useFakeTimers();
  const postMessage = vi.fn();
  const reader = new FoliateBridge(() => ({ postMessage }) as unknown as Window, 'frame', {});
  try {
    const pending = Promise.allSettled([reader.search('late'), reader.ttsNext(), reader.setTranslationMode('sentence'),
      reader.call('getChapterContentByHref', '1.xhtml')]);
    await vi.advanceTimersByTimeAsync(150000);
    for (const [msg] of postMessage.mock.calls) {
      window.dispatchEvent(new MessageEvent('message', {
        origin: location.origin, data: { ...msg, type: 'reply', ok: true, result: 'late result' },
      }));
    }
    expect(await pending).toEqual(Array(4).fill({ status: 'fulfilled', value: 'late result' }));
    const last = reader.ttsNext();
    reader.dispose();
    await expect(last).rejects.toThrow();
  } finally {
    reader.dispose();
    vi.useRealTimers();
  }
});

it('resumes only the failed part of a long sentence after an explicit retry', async () => {
  const { host, bridge, synth, click, emit } = await player();
  const first = '甲'.repeat(1024);
  const next = '乙'.repeat(1024);
  bridge.ttsHere.mockResolvedValue(first + next + '终');
  bridge.ttsNext.mockResolvedValue('');
  bridge.ttsPeekNext.mockResolvedValue('');
  await click('play');
  synth.mockRejectedValueOnce(Error('分段失败'));
  await emit('playing');
  await emit('ended');
  expect(host.textContent).toContain('分段失败');
  expect(bridge.ttsNext).not.toHaveBeenCalled();
  await click('play');
  await emit('playing');
  await emit('ended');
  await emit('ended');
  expect(synth.mock.calls.map(([p]) => p.text)).toEqual([first, next, next, '终']);
  expect(bridge.ttsNext).toHaveBeenCalledOnce();
});

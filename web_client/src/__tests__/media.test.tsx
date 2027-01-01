import { act } from 'react';
import { createRoot } from 'react-dom/client';
import { QueryClient, QueryClientProvider } from '@tanstack/react-query';
import { afterEach, expect, it, vi } from 'vitest';
import { api } from '../api/client';
import { TtsControlBar } from '../reader/TtsControlBar';
import { PdfTtsControl, pdfNarration, splitPdfSentences } from '../reader/PdfTtsControl';
import { comicMargins } from '../reader/comicImage';

afterEach(() => {
  vi.restoreAllMocks();
  vi.unstubAllGlobals();
  localStorage.clear();
});
it('trim respects single-pixel ink and intentionally broad margins', () => {
  const data = new Uint8ClampedArray(100 * 100 * 4).fill(255);
  expect(comicMargins(data, 100, 100)).toBeNull();
  for (let y = 10; y < 90; y++) for (let x = 10; x < 90; x++) data[(x + y * 100) * 4] = 0;
  expect(comicMargins(data, 100, 100)).toMatchObject({ left: 8, right: 8, top: 8, bottom: 8 });
  data[50 * 100 * 4] = 248;
  expect(comicMargins(data, 100, 100)?.left).toBe(0);
});

it('PDF skips blank pages, highlights native offsets only, preserves last sentence at boundaries', async () => {
  const original = '   第一\n句。  Last line.\n\n';
  expect(splitPdfSentences(original)).toEqual([
    { start: 3, end: 8, text: '第一 句。' },
    { start: 10, end: 20, text: 'Last line.' },
  ]);
  let page = 1;
  const onHighlight = vi.fn();
  const readPage = async (n: number) => ({
    text: n === 1 ? original : n === 3 ? '整页校正。第二句。' : '',
    native: n === 1,
  });
  const cursor = pdfNarration(() => ({
    page,
    total: 30,
    readPage,
    goToPage: (n) => (page = n),
    onHighlight,
    onClose: vi.fn(),
  }));
  expect(await cursor.ttsFromCfi('12')).toBe('Last line.');
  expect(onHighlight).toHaveBeenLastCalledWith({ page: 1, start: 10, end: 20 });
  expect(await cursor.ttsNext()).toBe('整页校正。');
  expect(page).toBe(3);
  expect(onHighlight).toHaveBeenLastCalledWith(null);
  expect(await cursor.ttsPrev()).toBe('Last line.');
  expect(page).toBe(1);
  expect(await cursor.ttsNextSection()).toBe('整页校正。');
  expect(await cursor.ttsNext()).toBe('第二句。');
  expect(await cursor.ttsNext()).toBe('');
  expect(await cursor.ttsPrev()).toBe('整页校正。');
});

it('stopping during a PDF skip rejects late text without highlight or navigation', async () => {
  const goToPage = vi.fn(),
    onHighlight = vi.fn();
  const readPage = vi.fn(async () => ({ text: '', native: true }));
  const cursor = pdfNarration(() => ({
    page: 1,
    total: 500,
    readPage,
    goToPage,
    onHighlight,
    onClose: vi.fn(),
  }));
  const pending = cursor.ttsHere();
  await cursor.ttsStop();
  expect(await pending).toBe('');
  expect(readPage).toHaveBeenCalledTimes(1);
  expect(await cursor.ttsHere()).toBe('');
  expect(readPage).toHaveBeenCalledTimes(501);
  expect(goToPage).not.toHaveBeenCalled();
  expect(onHighlight).toHaveBeenCalledTimes(1);
});

it('reads across long blank runs in either direction and can cancel a preview', async () => {
  let page = 1;
  const readPage = vi.fn(async (p: number) => p === 1 ? '第一句。' : p === 45 ? '末句。' : ' ');
  const cursor = pdfNarration(() => ({
    page, total: 45, readPage, goToPage: (p) => { page = p; }, onClose: vi.fn(),
  }));
  expect(await cursor.ttsHere()).toBe('第一句。');
  const stop = new AbortController();
  const preview = cursor.ttsPeekNext(stop.signal);
  stop.abort();
  expect(await preview).toBe('');
  expect(readPage).toHaveBeenCalledTimes(2);
  expect(await cursor.ttsPeekNext(new AbortController().signal)).toBe('末句。');
  expect(page).toBe(1);
  expect(await cursor.ttsNext()).toBe('末句。');
  expect(page).toBe(45);
  expect(await cursor.ttsPrev()).toBe('第一句。');
  expect(page).toBe(1);
});

async function player() {
  vi.stubGlobal('IS_REACT_ACT_ENVIRONMENT', true);
  const local = vi.fn();
  vi.stubGlobal('speechSynthesis', { speak: local, cancel: vi.fn(), getVoices: () => [] });
  const query = new QueryClient({ defaultOptions: { queries: { staleTime: Infinity } } });
  query.setQueryData(['servicesConfig'], {
    tts: {
      engine: 'openai',
      model: 'test',
      speed: 1,
      voice: 'sage',
      baseUrl: 'https://synthetic.invalid/v1',
    },
  });
  const bridge = {
    ttsHere: vi.fn(async () => '朗读正文。'),
    ttsNext: vi.fn(async () => ''),
    ttsPrev: vi.fn(async () => ''),
    ttsStop: vi.fn(async () => {}),
  };
  const host = document.createElement('div');
  const root = createRoot(host);
  const render = (closing = false) =>
    act(async () =>
      root.render(
        <QueryClientProvider client={query}>
          <TtsControlBar bridge={bridge} closing={closing} onClose={() => {}} />
        </QueryClientProvider>,
      ),
    );
  await render();
  const click = async (name: string) =>
    act(async () => host.querySelector<HTMLButtonElement>('[data-testid=tts-' + name + '-btn]')!.click());
  const close = () => act(async () => root.unmount());
  return { bridge, local, host, click, close, render };
}

it('a changed PDF correction drops pending speech before replaying the revised page', async () => {
  vi.stubGlobal('IS_REACT_ACT_ENVIRONMENT', true);
  vi.stubGlobal('speechSynthesis', { speak: vi.fn(), cancel: vi.fn(), getVoices: () => [] });
  const synth = vi.spyOn(api, 'synthesizeTts').mockImplementation(() => new Promise(() => {}));
  const client = new QueryClient({ defaultOptions: { queries: { staleTime: Infinity } } });
  client.setQueryData(['servicesConfig'], {
    tts: { engine: 'openai', model: 'test', speed: 1, voice: 'sage', baseUrl: 'https://synthetic.invalid/v1' },
  });
  const host = document.createElement('div');
  const root = createRoot(host);
  const render = (textRevision: string, text: string) => act(async () => root.render(
    <QueryClientProvider client={client}>
      <PdfTtsControl page={1} total={1} textRevision={textRevision} goToPage={vi.fn()} onClose={vi.fn()}
        readPage={async () => ({ text, native: false })} />
    </QueryClientProvider>,
  ));
  const play = () => act(async () =>
    host.querySelector<HTMLButtonElement>('[data-testid=tts-play-btn]')!.click());
  try {
    await render('a', '江上云影。');
    await play();
    expect(synth.mock.calls[0][0].text).toBe('江上云影。');
    expect(synth.mock.calls[0][1]!.aborted).toBe(false);
    await render('b', '江上新月。');
    expect(synth.mock.calls[0][1]!.aborted).toBe(true);
    expect(synth).toHaveBeenCalledOnce();
    await play();
    expect(synth.mock.calls[1][0].text).toBe('江上新月。');
  } finally {
    await act(async () => root.unmount());
    client.clear();
  }
});

it('aborts pending speech at the start of visual exit and stays stopped when reopened', async () => {
  const synth = vi.spyOn(api, 'synthesizeTts').mockImplementation(() => new Promise(() => {}));
  const { host, bridge, click, close, render } = await player();
  try {
    await click('play');
    expect(synth.mock.calls[0][1]!.aborted).toBe(false);
    await render(true);
    expect(host.querySelector('[data-speech-bar][data-closing][inert]')).toBeTruthy();
    expect(synth.mock.calls[0][1]!.aborted).toBe(true);
    expect(bridge.ttsStop).toHaveBeenCalledOnce();
    await render(false);
    expect(host.querySelector('[data-speech-bar][inert]')).toBeNull();
    expect(synth).toHaveBeenCalledOnce();
    expect(bridge.ttsNext).not.toHaveBeenCalled();
  } finally {
    await close();
  }
});

it('failed online synthesis pauses at this sentence without switching service or advancing', async () => {
  vi.spyOn(api, 'synthesizeTts').mockRejectedValue(new Error('断网'));
  const { bridge, local, host, click, close } = await player();
  await click('play');
  expect(host.textContent).toContain('重试本句');
  expect(host.textContent).toContain('断网');
  expect(local).not.toHaveBeenCalled();
  expect(bridge.ttsNext).not.toHaveBeenCalled();
  await click('play');
  expect(bridge.ttsHere).toHaveBeenCalledTimes(1);
  expect(api.synthesizeTts).toHaveBeenCalledTimes(2);
  await close();
});

it('closing during online synthesis aborts the request and ignores late audio', async () => {
  let finish!: (b: Blob) => void;
  const fetch = vi.spyOn(api, 'synthesizeTts').mockImplementation(() => new Promise((r) => (finish = r)));
  const { bridge, click, close } = await player();
  await click('play');
  const signal = fetch.mock.calls[0][1]!;
  await close();
  expect(signal.aborted).toBe(true);
  finish(new Blob(['ID3'], { type: 'audio/mpeg' }));
  await Promise.resolve();
  expect(bridge.ttsNext).not.toHaveBeenCalled();
});

it('replaying uses a bounded in-player audio cache and does not advance on play rejection', async () => {
  const fetch = vi.spyOn(api, 'synthesizeTts').mockResolvedValue(new Blob(['ID3'], { type: 'audio/mpeg' }));
  vi.stubGlobal('URL', { createObjectURL: vi.fn(() => 'blob:test'), revokeObjectURL: vi.fn() });
  vi.spyOn(HTMLMediaElement.prototype, 'pause').mockImplementation(() => {});
  const play = vi.spyOn(HTMLMediaElement.prototype, 'play').mockResolvedValue();
  const { bridge, click, host, close } = await player();
  await click('play');
  await click('stop');
  play.mockRejectedValue(new Error('play blocked'));
  await click('play');
  expect(fetch).toHaveBeenCalledTimes(1);
  expect(play).toHaveBeenCalledTimes(2);
  expect(bridge.ttsNext).not.toHaveBeenCalled();
  expect(host.textContent).toContain('无法播放音频');
  expect(URL.revokeObjectURL).toHaveBeenCalledTimes(2);
  await close();
});

it('switching voice services and minimizing keep the sentence and the original timer', async () => {
  const synth = vi.spyOn(api, 'synthesizeTts').mockImplementation(() => new Promise(() => {}));
  const { host, bridge, click, close } = await player();
  const select = (label: string, value: string) =>
    act(async () => {
      const field = host.querySelector<HTMLSelectElement>('[aria-label="' + label + '"]')!;
      field.value = value;
      field.dispatchEvent(new Event('change', { bubbles: true }));
    });
  const button = (label: string) =>
    act(async () => host.querySelector<HTMLButtonElement>('[title="' + label + '"]')!.click());
  await select('定时停止', '20');
  await click('play');
  await button('收起朗读');
  const now = Date.now();
  vi.spyOn(Date, 'now').mockReturnValue(now + 300000);
  await act(async () => {
    document.dispatchEvent(new Event('visibilitychange'));
  });
  expect(host.textContent).toContain('剩 15 分');
  await button('展开朗读');
  expect(synth).toHaveBeenCalledTimes(1);
  await select('朗读引擎', 'browser');
  expect(synth.mock.calls[0][1]!.aborted).toBe(true);
  await select('朗读引擎', 'online');
  expect(host.textContent).toContain('剩 15 分');
  expect(host.textContent).toContain('朗读正文。');
  expect(bridge.ttsStop).not.toHaveBeenCalled();
  expect(synth).toHaveBeenCalledTimes(1);
  await click('play');
  expect(bridge.ttsHere).toHaveBeenCalledTimes(1);
  expect(synth).toHaveBeenCalledTimes(2);
  vi.spyOn(Date, 'now').mockReturnValue(now + 1201000);
  await act(async () => {
    document.dispatchEvent(new Event('visibilitychange'));
  });
  expect(host.textContent).toContain('定时已到');
  expect(synth.mock.calls[1][1]!.aborted).toBe(true);
  expect(bridge.ttsStop).toHaveBeenCalledTimes(1);
  await close();
});

it('audition pauses book speech, never overwrites the selected voice or resumes without a click', async () => {
  const synth = vi.spyOn(api, 'synthesizeTts').mockImplementation(() => new Promise(() => {}));
  const { host, bridge, click, close } = await player();
  await click('play');
  await act(async () => host.querySelector<HTMLButtonElement>('[title=试听音色]')!.click());
  expect(synth.mock.calls[0][1]!.aborted).toBe(true);
  await act(async () => {
    const el = host.querySelector<HTMLInputElement>('[aria-label=试听音色]')!;
    Object.getOwnPropertyDescriptor(HTMLInputElement.prototype, 'value')!.set!.call(el, 'alternative');
    el.dispatchEvent(new Event('input', { bubbles: true }));
  });
  await act(async () => host.querySelector<HTMLButtonElement>('[data-testid=settings-preview-tts]')!.click());
  expect(synth.mock.calls[1][0].voice).toBe('alternative');
  expect(synth.mock.calls[1][0].text).toContain('午后');
  await act(async () => host.querySelector<HTMLButtonElement>('[title=返回朗读]')!.click());
  expect(synth.mock.calls[1][1]!.aborted).toBe(true);
  expect(synth).toHaveBeenCalledTimes(2);
  expect(host.textContent).toContain('继续');
  await click('play');
  expect(synth.mock.calls[2][0].voice).toBe('sage');
  expect(synth.mock.calls[2][0].text).toBe('朗读正文。');
  expect(bridge.ttsHere).toHaveBeenCalledTimes(1);
  await close();
});

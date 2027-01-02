import { resetCloudState } from '../api/cloudState';
import { act, StrictMode } from 'react';
import { createRoot } from 'react-dom/client';
import { afterEach, beforeEach, expect, it, vi } from 'vitest';
import { api, requestJson } from '../api/client';
import { SelectionSettings } from '../components/SelectionSettings';
import { SelectionSearchSettings } from '../components/SelectionSearchSettings';
import { PdfSelectionMenu } from '../reader/PdfSelectionMenu';
import { SelectionSearch } from '../reader/SelectionSearch';
import { encodePdfSelectionAnchor } from '../reader/locators';
import { customEngines, searchTemplateHost } from '../reader/selectionEngines';
import { saveSelectionPreferences, selectionPreferences } from '../reader/selectionPreferences';
import { translateSelection } from '../reader/translationPreferences';

const library = vi.hoisted(() => ({ key: 'library-one:v1' }));
vi.mock('../api/client', () => ({
  libraryStorageKey: (key: string) => library.key + ':' + key,
  requestJson: vi.fn(),
  api: {
    translateTexts: vi.fn(), listReadingData: vi.fn(async () => ({ items: [] })),
    getServicesConfig: vi.fn(async () => ({ tts: { engine: 'browser', speed: 1 } })),
  },
}));

const profile = {
  provider: 'custom', host: 'fixture.invalid', model: '', scope: 'bound',
  sourceLang: 'en', targetLang: 'ja', destination: 'a'.repeat(64), available: true, independent: true,
};
const consent = { destination: profile.destination, label: 'custom · fixture.invalid' };
const shared = { values: { translateService: 'deepl', translateTo: 'ja' }, conflicts: [] };
const host = document.createElement('div');
let root: ReturnType<typeof createRoot>;
const mark = vi.fn(async () => {});
const selected = vi.fn(() => true);
const sent = vi.mocked(api.translateTexts);
const cfi = encodePdfSelectionAnchor({ startPage: 2, startOffset: 4, endPage: 2, endOffset: 8 });

beforeEach(() => {
  library.key = 'library-one:v1';
  vi.useFakeTimers();
  vi.stubGlobal('IS_REACT_ACT_ENVIRONMENT', true);
  vi.spyOn(document, 'hidden', 'get').mockReturnValue(false);
  root = createRoot(host);
  selected.mockReturnValue(true);
  vi.mocked(requestJson).mockImplementation(async (url: string) =>
    (url.includes('/profile') ? profile : shared) as never);
  sent.mockResolvedValue({ translation: 'translated' } as Awaited<ReturnType<typeof api.translateTexts>>);
});
afterEach(() => {
  act(() => root.unmount());
  vi.useRealTimers();
  resetCloudState();
  localStorage.clear();
  vi.clearAllMocks();
  vi.restoreAllMocks();
  vi.unstubAllGlobals();
});
const advance = async (ms = 500) => { await act(async () => { await vi.advanceTimersByTimeAsync(ms); }); };
const click = async (title: string) => {
  await act(async () => { host.querySelector<HTMLButtonElement>('button[title="' + title + '"]')!.click(); });
};
function menu(gesture?: number, anchor = cfi, allowCopy = true) {
  act(() => root.render(
    <StrictMode>
      <PdfSelectionMenu
        key={String(gesture) + anchor}
        selection={{ gesture, text: 'sample', cfi: anchor, pageNumber: 2, x: 50, y: 80, stillSelected: selected }}
        bookKey="book" allowCopy={allowCopy} backRef={null} mark={mark}
        marks={{ markType: 'underline', color: '143556', values: {}, error: '', rememberColor: vi.fn(), setMarkType: vi.fn() }}
        close={vi.fn()} ask={vi.fn()} thought={vi.fn()} share={vi.fn()} stage={vi.fn()} narrate={vi.fn()}
      />
    </StrictMode>,
  ));
}

it('defaults to manual and isolates browser grants by library generation', async () => {
  menu(1);
  await advance();
  expect(mark).not.toHaveBeenCalled();
  expect(requestJson).not.toHaveBeenCalled();
  const confirm = vi.spyOn(window, 'confirm').mockReturnValueOnce(false).mockReturnValue(true);
  act(() => root.render(<SelectionSettings />));
  const settings = host.querySelectorAll('input');
  await act(async () => settings[0].click());
  expect(confirm.mock.calls[0][0]).toContain(profile.host);
  expect(selectionPreferences()).toEqual({ mark: false, translation: undefined });
  await act(async () => settings[0].click());
  await act(async () => settings[1].click());
  expect(selectionPreferences().translation?.destination).toBe(profile.destination);
  expect(selectionPreferences().mark).toBe(true);
  expect(sent).not.toHaveBeenCalled();
  expect(JSON.stringify(localStorage)).not.toContain('sample');
  library.key = 'library-one:v2';
  expect(selectionPreferences().mark).toBe(false);
  expect(selectionPreferences().translation).toBeUndefined();
  library.key = 'library-two:v1';
  expect(selectionPreferences().mark).toBe(false);
  expect(selectionPreferences().translation).toBeUndefined();
  library.key = 'library-one:v1';
  expect(selectionPreferences().translation?.destination).toBe(profile.destination);
});

it('waits for one final trusted selection, ignores OCR, collapsed and programmatic ranges', async () => {
  saveSelectionPreferences({ mark: true, translation: consent });
  menu();
  await advance();
  menu(1, 'pdf-rect:v1:p=2&r=0.1,0.2,0.5,0.7');
  await advance();
  selected.mockReturnValue(false);
  menu(2);
  await advance();
  expect(sent).not.toHaveBeenCalled();
  expect(mark).not.toHaveBeenCalled();
  selected.mockReturnValue(true);
  menu(3);
  await advance(300);
  menu(4);
  await advance(400);
  expect(sent).not.toHaveBeenCalled();
  await advance(200);
  expect(mark).toHaveBeenCalledTimes(1);
  expect(mark).toHaveBeenCalledWith(expect.objectContaining({ text: 'sample', cfi }), '143556', true);
  expect(sent).toHaveBeenCalledTimes(1);
  expect(sent).toHaveBeenCalledWith({
    usage: 'selection', scope: 'bound', provider: 'custom', bookKey: 'book', texts: ['sample'], targetLang: 'ja',
  });
  expect(host.textContent).toContain('translated');
  expect(JSON.stringify(localStorage)).not.toContain('sample');
});

it('a manual action cancels delayed work and the retry sends only explicitly selected languages', async () => {
  saveSelectionPreferences({ translation: consent, mark: true });
  menu(7, cfi, false);
  await click('翻译');
  await advance();
  expect(sent).toHaveBeenCalledTimes(1);
  expect(mark).not.toHaveBeenCalled();
  expect(host.querySelector('button[title="复制原文"]')).toBeNull();
  expect(host.querySelector('button[title="复制译文"]')).toBeNull();
  const lang = host.querySelector<HTMLSelectElement>('select[aria-label="本次目标语言"]')!;
  act(() => {
    lang.value = 'fr';
    lang.dispatchEvent(new Event('change', { bubbles: true }));
  });
  expect(sent).toHaveBeenCalledTimes(1);
  const retry = Array.from(host.querySelectorAll('button')).find((b) => b.textContent === '重新翻译')!;
  await act(async () => retry.click());
  expect(sent.mock.calls.at(-1)?.[0]).toEqual({
    usage: 'selection', scope: 'bound', provider: 'custom', bookKey: 'book', texts: ['sample'], sourceLang: 'en', targetLang: 'fr',
  });
  expect(sent).toHaveBeenCalledTimes(2);
});

it('stops automatic submission on a stale range, lost consent, changed destination or unavailable route', async () => {
  const run = (check: () => Promise<boolean>) => translateSelection('sample', 'book', () => true,
    { automatic: consent, stillSelected: check });
  saveSelectionPreferences({ translation: consent });
  await expect(run(async () => false)).rejects.toThrow('未发送');
  await expect(run(async () => {
    saveSelectionPreferences({ translation: undefined });
    return true;
  })).rejects.toThrow('未发送');
  saveSelectionPreferences({ translation: consent });
  await expect(run(async () => {
    library.key = 'library-two:v1';
    saveSelectionPreferences({ translation: consent });
    return true;
  })).rejects.toThrow('未发送');
  for (const patch of [{ destination: 'b'.repeat(64) }, { available: false }, { destination: undefined }]) {
    saveSelectionPreferences({ translation: consent });
    vi.mocked(requestJson).mockResolvedValueOnce(shared).mockResolvedValueOnce({ ...profile, ...patch });
    await expect(run(async () => true)).rejects.toThrow('自动翻译已关闭');
    expect(selectionPreferences().translation).toBeUndefined();
  }
  expect(sent).not.toHaveBeenCalled();
});

it('validates a stable HTTP destination and never opens a dictionary without an explicit click', async () => {
  for (const template of ['javascript:{query}', 'https://{query}.example/search?q={query}',
    'https://word.invalid/s?api_key=no&q={query}',
    'https://user:password@foo.invalid/{query}', 'https://word.invalid/', 'http:///{query}', 'data:text/plain,{query}']) {
    expect(searchTemplateHost(template)).toBe('');
  }
  const open = vi.spyOn(window, 'open').mockReturnValue(null);
  act(() => root.render(<SelectionSearchSettings />));
  const fields = host.querySelectorAll('input');
  const fill = (input: HTMLInputElement, text: string) => act(() => {
    Object.getOwnPropertyDescriptor(HTMLInputElement.prototype, 'value')!.set!.call(input, text);
    input.dispatchEvent(new Event('input', { bubbles: true }));
  });
  fill(fields[0], '示例词典');
  fill(fields[1], 'https://word.invalid/d/{query}?term={query}');
  act(() => host.querySelector('button')!.click());
  expect(customEngines()).toHaveLength(1);
  library.key = 'library-one:v2';
  expect(customEngines()).toEqual([]);
  library.key = 'library-one:v1';
  act(() => root.render(<SelectionSearch text="A&B?" />));
  expect(host.textContent).toContain('word.invalid');
  expect(open).not.toHaveBeenCalled();
  await click('在新标签页搜索');
  expect(open).toHaveBeenCalledWith('https://word.invalid/d/A%26B%3F?term=A%26B%3F', '_blank', 'noopener,noreferrer');
  expect(JSON.stringify(localStorage)).not.toContain('A&B?');
  act(() => root.render(<SelectionSearchSettings />));
  act(() => Array.from(host.querySelectorAll('button')).find((b) => b.textContent === '删除')!.click());
  expect(customEngines()).toEqual([]);
});

it('system-default previews match local languages, stop on dismissal and respect unrelated speech', async () => {
  const cancel = vi.fn();
  const speak = vi.fn();
  const voices = [
    { lang: 'en', localService: false },
    { lang: 'en-US', localService: true },
    { lang: 'ja', localService: true },
  ];
  const synth = { speaking: true, cancel, speak, getVoices: () => voices };
  vi.stubGlobal('speechSynthesis', synth);
  vi.stubGlobal('SpeechSynthesisUtterance', class { constructor(public text: string) {} });
  menu();
  await click('翻译');
  await click('试听原文');
  expect(speak).not.toHaveBeenCalled();
  expect(cancel).not.toHaveBeenCalled();
  synth.speaking = false;
  await click('试听原文');
  expect(speak.mock.calls[0][0]).toMatchObject({ text: 'sample', voice: voices[1] });
  await click('试听译文');
  expect(speak.mock.calls[1][0]).toMatchObject({ text: 'translated', voice: voices[2] });
  expect(cancel).toHaveBeenCalledTimes(1);
  await click('关闭结果');
  expect(cancel).toHaveBeenCalledTimes(2);
});

import { afterEach, expect, it, vi } from 'vitest';
import { api, requestJson } from '../api/client';
import { languageOverrides, translateSelection } from '../reader/translationPreferences';

vi.mock('../api/client', () => ({ requestJson: vi.fn(), api: { translateTexts: vi.fn() } }));
afterEach(() => {
  vi.resetAllMocks();
  vi.unstubAllGlobals();
});

it('keeps selection, book language and unspecified server defaults separate', () => {
  const values = { translateFrom: 'Auto', translateTo: 'ja', fullTextTranslateFrom: 'de' };
  expect(languageOverrides(values, true)).toEqual({ sourceLang: 'auto', targetLang: 'ja' });
  expect(languageOverrides(values)).toEqual({ sourceLang: 'de' });
  expect(languageOverrides({})).toEqual({});
});

it('does not send a stale selection or a selection with unresolved services', async () => {
  vi.mocked(requestJson).mockResolvedValueOnce({ values: {}, conflicts: ['translateService'] });
  await expect(translateSelection('sample', 'book', () => true)).rejects.toThrow('冲突');
  expect(requestJson).toHaveBeenCalledTimes(1);
  vi.mocked(requestJson)
    .mockResolvedValueOnce({ values: {}, conflicts: [] })
    .mockResolvedValueOnce({ scope: 'old' });
  expect(await translateSelection('sample', 'book', () => false)).toBe('');
  expect(api.translateTexts).not.toHaveBeenCalled();
});

it('binds only the requested overrides so changed service defaults invalidate the scope', async () => {
  vi.mocked(requestJson)
    .mockResolvedValueOnce({ values: { translateFrom: 'Auto' }, conflicts: [] })
    .mockResolvedValueOnce({ scope: 'selected', sourceLang: 'auto', targetLang: 'fr', provider: 'deepl' });
  vi.mocked(api.translateTexts).mockResolvedValueOnce({ translation: 'sample' } as Awaited<
    ReturnType<typeof api.translateTexts>
  >);
  expect(await translateSelection('text', 'book', () => true)).toBe('sample');
  expect(api.translateTexts).toHaveBeenCalledWith({
    texts: ['text'],
    bookKey: 'book',
    scope: 'selected',
    sourceLang: 'auto',
  });
});

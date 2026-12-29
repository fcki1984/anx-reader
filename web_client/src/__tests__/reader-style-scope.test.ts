import { expect, it, vi } from 'vitest';
import { api, libraryStorageKey } from '../api/client';
import {
  DEFAULT_READER_STYLE,
  loadReaderStyle,
  saveReaderStyle,
  toFoliateStylePayload,
} from '../reader/readerStyle';
import { enableRule, orderedRules, ruleEnabled, saveRuleOrder } from '../reader/ruleSelection';

it('keeps book paper, local CSS consent and replacement switches in their original library and generation', async () => {
  let libraryId = 'one',
    generation = 'v1';
  vi.stubGlobal(
    'fetch',
    vi.fn(async (url: string) => Response.json(url === '/api/auth/logout' ? { ok: true } : { deviceId: 'web', libraryId, generation })),
  );
  try {
    await api.me();
    const settings = {
      ...DEFAULT_READER_STYLE,
      fontSize: 1.65,
      customCSS: 'p {color: red}',
      customCSSEnabled: true,
      customInkColor: '#16425a',
      bgimg: 'day.jpg',
      nightImage: 'night.jpg',
      selectedMode: 'night' as const,
    };
    saveReaderStyle(settings);
    enableRule('rule', true);
    const rules = [{ id: 'a' }, { id: 'b' }];
    saveRuleOrder(['b', 'a']);
    const old = libraryStorageKey('style');
    const expectOriginal = () => {
      expect(loadReaderStyle()).toMatchObject(settings);
      expect(ruleEnabled('rule')).toBe(true);
      expect(orderedRules(rules)).toEqual([rules[1], rules[0]]);
      const payload = toFoliateStylePayload(loadReaderStyle(), {
        ink: '#000000',
        paper: '#ffffff',
        reduceMotion: true,
      });
      const image = new URL(String(payload.backgroundImage));
      expect(image.pathname).toBe('/api/assets/bgimg/night.jpg');
      expect(image.searchParams.get('libraryId')).toBe('one');
      expect(image.searchParams.get('generation')).toBe('v1');
    };
    expectOriginal();
    generation = 'v2';
    await expect(api.me()).rejects.toMatchObject({ status: 409 });
    expect(libraryStorageKey('style')).toBe(old);
    expectOriginal();
    for (const [lib, gen] of [
      ['one', 'v2'],
      ['two', 'v1'],
    ]) {
      await api.logout();
      libraryId = lib;
      generation = gen;
      await api.me();
      expect(loadReaderStyle()).toEqual(DEFAULT_READER_STYLE);
      expect(ruleEnabled('rule')).toBe(false);
      expect(orderedRules(rules)).toEqual(rules);
      saveRuleOrder(['a', 'b']);
      saveReaderStyle({ ...DEFAULT_READER_STYLE, fontSize: 2 });
    }
    await api.logout();
    libraryId = 'one';
    generation = 'v1';
    await api.me();
    expectOriginal();
  } finally {
    await api.logout();
    localStorage.clear();
    vi.unstubAllGlobals();
  }
});

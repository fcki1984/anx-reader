import { cloudState, resetCloudState } from '../api/cloudState';
import { cloudStyle, stylePatch } from '../reader/useEpubStyle';
import { expect, it, vi } from 'vitest';
import { api, libraryStorageKey } from '../api/client';
import {
  DEFAULT_READER_STYLE,
  toFoliateStylePayload,
} from '../reader/readerStyle';
import { enableRule, orderedRules, ruleEnabled, saveRuleOrder } from '../reader/ruleSelection';

it('keeps paper and CSS in cloud style, with separate edition-safe replacement switches', async () => {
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
    const payload = await stylePatch({}, settings, settings, '#ffffff', '#111111');
    const restored = { ...DEFAULT_READER_STYLE, ...await cloudStyle(payload, [], ['day.jpg', 'night.jpg']) };
    expect(restored.customCSSEnabled).toBe(true);
    expect(restored.customCSS).toBe(settings.customCSS);
    expect(restored.fontSize).toBe(settings.fontSize);
    localStorage.setItem(libraryStorageKey('anx.web.readerStyle.v1'), JSON.stringify({ fontSize: 2.4 }));
    expect(await cloudStyle({}, [], [])).toEqual({});
    enableRule('rule', true);
    const rules = [{ id: 'a' }, { id: 'b' }];
    saveRuleOrder(['b', 'a']);
    const old = libraryStorageKey('style');
    expect(cloudState.getItem(libraryStorageKey('anx.web.readerStyle.v1'))).toBeNull();
    const expectOriginal = () => {
      expect(ruleEnabled('rule')).toBe(true);
      expect(orderedRules(rules)).toEqual([rules[1], rules[0]]);
      const payload = toFoliateStylePayload(restored, {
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
      expect(ruleEnabled('rule')).toBe(false);
      expect(orderedRules(rules)).toEqual(rules);
      saveRuleOrder(['a', 'b']);
    }
    await api.logout();
    libraryId = 'one';
    generation = 'v1';
    await api.me();
    expectOriginal();
  } finally {
    await api.logout();
    resetCloudState();
    localStorage.clear();
    vi.unstubAllGlobals();
  }
});

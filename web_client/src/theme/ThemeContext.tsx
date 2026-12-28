import React, { createContext, useContext, useEffect, useMemo, useState } from 'react';
import { useQuery } from '@tanstack/react-query';
import { api, libraryStorageKey } from '../api/client';
import { useInterfaceFont } from './useInterfaceFont';
import { useSharedPreferences } from './sharedPreferences';
import {
  applyThemeTokensToDom,
  READER_PALETTES,
  resolveThemeTokens,
  type AppPaletteId,
  type PaletteId,
  type ResolvedThemeTokens,
  type ThemeModePref,
} from './readerPalette';

const keys = {
  paletteId: 'themeColor',
  themeMode: 'themeMode',
  interfaceFont: 'interfaceFont',
  trueDark: 'trueDarkMode',
  eInk: 'eInkMode',
  showStatisticsTab: 'bottomNavigatorShowStatistics',
  showAiTab: 'bottomNavigatorShowAI',
  showNotesTab: 'bottomNavigatorShowNote',
  autoHideBottomBar: 'autoHideBottomBar',
  openBookAnimation: 'openBookAnimation',
} as const;
const navigation = new Set([
  'showStatisticsTab',
  'showAiTab',
  'showNotesTab',
  'autoHideBottomBar',
  'openBookAnimation',
]);

export interface AppearancePrefs {
  paletteId: AppPaletteId;
  openBookAnimation: boolean;
  themeMode: ThemeModePref;
  interfaceFont: string;
  trueDark: boolean;
  eInk: boolean;
  reduceMotion: boolean;
  showActionLabels: boolean;
  showStatisticsTab: boolean;
  showAiTab: boolean;
  showNotesTab: boolean;
  autoHideBottomBar: boolean;
}

const defaults: AppearancePrefs = {
  paletteId: 'pine',
  openBookAnimation: true,
  themeMode: 'system',
  interfaceFont: 'system',
  trueDark: false,
  eInk: false,
  reduceMotion: false,
  showActionLabels: true,
  showStatisticsTab: true,
  showAiTab: true,
  showNotesTab: true,
  autoHideBottomBar: false,
};

const STORAGE_KEY = 'anx.web.appearance.v1';
type AppearanceResult = 'applied' | 'empty' | 'failed';
interface ThemeContextValue {
  prefs: AppearancePrefs;
  interfaceFont: ReturnType<typeof useInterfaceFont>;
  tokens: ResolvedThemeTokens;
  reduceMotion: boolean;
  saving: boolean;
  failed: boolean;
  updatePrefs: (patch: Partial<AppearancePrefs>) => void;
  syncFromCloud: () => Promise<AppearanceResult>;
}

const ThemeContext = createContext<ThemeContextValue | null>(null);
export function paletteSeed(id: AppPaletteId) {
  const color = READER_PALETTES[id as PaletteId]?.seed ?? id;
  return Number.parseInt('ff' + color.slice(1), 16);
}

function fromSeed(value: unknown): AppPaletteId {
  const match = Object.values(READER_PALETTES).find((p) => p.id === value || paletteSeed(p.id) === value);
  if (match) return match.id;
  const color =
    typeof value === 'number' && Number.isInteger(value) && value >= 0 && value <= 0xffffffff
      ? '#' + (value & 0xffffff).toString(16).padStart(6, '0')
      : value;
  return typeof color === 'string' && /^#[0-9a-f]{6}$/i.test(color)
    ? (color.toLowerCase() as AppPaletteId)
    : defaults.paletteId;
}

export function appearancePrefs(
  previous: Record<string, unknown>,
  appearance: Record<string, unknown>,
  shelf: Record<string, unknown>,
) {
  const result = { ...defaults };
  for (const key of Object.keys(defaults) as (keyof AppearancePrefs)[]) {
    const group = navigation.has(key) ? shelf : appearance;
    const value =
      key === 'reduceMotion' || key === 'showActionLabels'
        ? previous[key]
        : (group[keys[key]] ?? previous[key]);
    if (key === 'paletteId') {
      result.paletteId = fromSeed(value);
    } else if (key === 'interfaceFont') {
      if (typeof value === 'string' && /^anxFont_[a-f0-9]{12}$/.test(value)) result.interfaceFont = value;
    } else if (key === 'themeMode') {
      if (value === 'dark' || value === 'light' || value === 'system') result.themeMode = value;
    } else if (typeof value === 'boolean') result[key] = value;
  }
  return result;
}

function loadStoredPrefs() {
  try {
    return JSON.parse(localStorage.getItem(libraryStorageKey(STORAGE_KEY)) || '{}') ?? {};
  } catch {
    return {};
  }
}

function useMedia(query: string) {
  const [matches, setMatches] = useState(() => window.matchMedia?.(query).matches ?? false);
  useEffect(() => {
    const media = window.matchMedia?.(query);
    const update = () => setMatches(media.matches);
    media?.addEventListener('change', update);
    return () => media?.removeEventListener('change', update);
  }, [query]);
  return matches;
}

export function ThemeProvider({ children }: { children: React.ReactNode }) {
  const [stored, setStored] = useState(loadStoredPrefs);
  const [pending, setPending] = useState<Partial<AppearancePrefs>>({});
  const old = useQuery({ queryKey: ['preferences', 'web_appearance'], queryFn: api.getWebAppearance });
  const appearance = useSharedPreferences('appearance');
  const shelf = useSharedPreferences('shelf');
  const [storageFailed, setStorageFailed] = useState(false);
  const prefs = useMemo(
    () => ({
      ...appearancePrefs(
        {
          ...stored,
          ...old.data?.payload,
          reduceMotion: stored.reduceMotion ?? old.data?.payload.reduceMotion,
          showActionLabels: stored.showActionLabels,
        },
        appearance.values,
        shelf.values,
      ),
      ...pending,
    }),
    [stored, old.data, appearance.values, shelf.values, pending],
  );
  const interfaceFont = useInterfaceFont(prefs.interfaceFont);
  const systemDark = useMedia('(prefers-color-scheme: dark)');
  const systemReduced = useMedia('(prefers-reduced-motion: reduce)');
  const reduceMotion = systemReduced || prefs.eInk || prefs.reduceMotion;
  const isDark = prefs.themeMode === 'dark' || (prefs.themeMode === 'system' && systemDark);
  const tokens = useMemo(() => resolveThemeTokens({ ...prefs, isDark }), [prefs, isDark]);

  useEffect(() => {
    applyThemeTokensToDom(tokens, { eInk: prefs.eInk, reduceMotion });
    try {
      localStorage.setItem(libraryStorageKey(STORAGE_KEY), JSON.stringify(prefs));
      setStorageFailed(false);
    } catch {
      setStorageFailed(true);
    }
  }, [tokens, prefs, reduceMotion]);

  function updatePrefs(patch: Partial<AppearancePrefs>) {
    const { reduceMotion, showActionLabels, ...cloud } = patch;
    if (reduceMotion !== undefined || showActionLabels !== undefined) {
      setStored((prev: Record<string, unknown>) => ({
        ...prev,
        ...(reduceMotion !== undefined ? { reduceMotion } : {}),
        ...(showActionLabels !== undefined ? { showActionLabels } : {}),
      }));
    }
    const display: Record<string, unknown> = {};
    const tabs: Record<string, unknown> = {};
    for (const key of Object.keys(keys) as (keyof typeof keys)[]) {
      if (patch[key] === undefined) continue;
      const fields = navigation.has(key) ? tabs : display;
      fields[keys[key]] = key === 'paletteId' ? paletteSeed(patch.paletteId!) : patch[key];
    }
    if (!Object.keys(cloud).length) return;
    setPending((previous) => ({ ...previous, ...cloud }));
    const saves: Promise<void>[] = [];
    if (Object.keys(display).length) saves.push(appearance.save(display));
    if (Object.keys(tabs).length) saves.push(shelf.save(tabs));
    void Promise.allSettled(saves).then(() =>
      setPending((previous) => {
        const next = { ...previous };
        for (const field of Object.keys(cloud) as (keyof typeof keys)[]) {
          if (previous[field] === cloud[field]) delete next[field];
        }
        return next;
      }),
    );
  }

  async function syncFromCloud(): Promise<AppearanceResult> {
    const [a, b] = await Promise.all([appearance.refresh(), shelf.refresh()]);
    if (a.isError || b.isError) return 'failed';
    return Object.keys({ ...a.data?.values, ...b.data?.values }).some((key) =>
      Object.values<string>(keys).includes(key),
    )
      ? 'applied'
      : 'empty';
  }

  return (
    <ThemeContext.Provider
      value={{
        prefs,
        interfaceFont,
        tokens,
        updatePrefs,
        syncFromCloud,
        reduceMotion,
        saving: appearance.saving || shelf.saving,
        failed:
          appearance.failed ||
          shelf.failed ||
          storageFailed ||
          shelf.conflicts.some((key) => Object.values<string>(keys).includes(key)),
      }}
    >
      {children}
    </ThemeContext.Provider>
  );
}

export function useAnxTheme(): ThemeContextValue {
  const ctx = useContext(ThemeContext);
  if (!ctx) throw new Error('useAnxTheme must be used inside ThemeProvider');
  return ctx;
}

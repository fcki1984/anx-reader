import React, { createContext, useCallback, useContext, useEffect, useMemo, useRef, useState } from 'react';
import { api } from '../api/client';
import {
  applyThemeTokensToDom,
  resolveThemeTokens,
  type PaletteId,
  type ResolvedThemeTokens,
  type ThemeModePref,
} from './readerPalette';

export interface AppearancePrefs {
  paletteId: PaletteId;
  themeMode: ThemeModePref;
  trueDark: boolean;
  eInk: boolean;
  reduceMotion: boolean;
  showStatisticsTab: boolean;
  showAiTab: boolean;
  showNotesTab: boolean;
}

const DEFAULT_PREFS: AppearancePrefs = {
  paletteId: 'pine',
  themeMode: 'system',
  trueDark: false,
  eInk: false,
  reduceMotion: false,
  showStatisticsTab: true,
  showAiTab: true,
  showNotesTab: true,
};

const STORAGE_KEY = 'anx.web.appearance.v1';

interface ThemeContextValue {
  prefs: AppearancePrefs;
  tokens: ResolvedThemeTokens;
  updatePrefs: (patch: Partial<AppearancePrefs>) => void;
  syncFromCloud: () => Promise<boolean>;
}

const ThemeContext = createContext<ThemeContextValue | null>(null);

function loadStoredPrefs(): AppearancePrefs {
  try {
    const raw = localStorage.getItem(STORAGE_KEY);
    if (!raw) return DEFAULT_PREFS;
    return { ...DEFAULT_PREFS, ...(JSON.parse(raw) as Partial<AppearancePrefs>) };
  } catch {
    return DEFAULT_PREFS;
  }
}

export function ThemeProvider({ children }: { children: React.ReactNode }) {
  const [prefs, setPrefs] = useState<AppearancePrefs>(loadStoredPrefs);
  const [systemDark, setSystemDark] = useState(() =>
    typeof window !== 'undefined' && window.matchMedia
      ? window.matchMedia('(prefers-color-scheme: dark)').matches
      : false,
  );
  const syncTimerRef = useRef<number | null>(null);

  useEffect(() => {
    if (!window.matchMedia) return;
    const mq = window.matchMedia('(prefers-color-scheme: dark)');
    const onChange = (e: MediaQueryListEvent) => setSystemDark(e.matches);
    mq.addEventListener('change', onChange);
    return () => mq.removeEventListener('change', onChange);
  }, []);

  const syncFromCloud = useCallback(async (): Promise<boolean> => {
    try {
      const res = await api.getAllPreferences();
      const cloudApp = res.preferences?.web_appearance?.payload;
      if (cloudApp && typeof cloudApp === 'object') {
        setPrefs((prev) => ({
          ...prev,
          ...(cloudApp as Partial<AppearancePrefs>),
        }));
        return true;
      }
      return false;
    } catch {
      return false;
    }
  }, []);

  const isDark =
    prefs.themeMode === 'dark' || (prefs.themeMode === 'system' && systemDark);

  const tokens = useMemo(
    () =>
      resolveThemeTokens({
        paletteId: prefs.paletteId,
        isDark,
        trueDark: prefs.trueDark,
        eInk: prefs.eInk,
      }),
    [prefs.paletteId, isDark, prefs.trueDark, prefs.eInk],
  );

  useEffect(() => {
    applyThemeTokensToDom(tokens, {
      eInk: prefs.eInk,
      reduceMotion: prefs.reduceMotion,
    });
    try {
      localStorage.setItem(STORAGE_KEY, JSON.stringify(prefs));
    } catch {
      // ignore storage quota errors
    }
  }, [tokens, prefs]);

  const updatePrefs = (patch: Partial<AppearancePrefs>) => {
    setPrefs((prev) => {
      const next = { ...prev, ...patch };
      if (syncTimerRef.current) window.clearTimeout(syncTimerRef.current);
      syncTimerRef.current = window.setTimeout(() => {
        void api
          .patchPreferenceGroup('web_appearance', next as unknown as Record<string, unknown>)
          .catch(() => {});
      }, 400);
      return next;
    });
  };

  return (
    <ThemeContext.Provider value={{ prefs, tokens, updatePrefs, syncFromCloud }}>
      {children}
    </ThemeContext.Provider>
  );
}

export function useAnxTheme(): ThemeContextValue {
  const ctx = useContext(ThemeContext);
  if (!ctx) throw new Error('useAnxTheme must be used inside ThemeProvider');
  return ctx;
}

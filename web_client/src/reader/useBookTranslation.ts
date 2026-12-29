import { useCallback, useEffect, useRef, useState, type RefObject } from 'react';
import { api, libraryStorageKey } from '../api/client';
import { cloudState } from '../api/cloudState';
import { onReaderStateChange } from './readerState';
import { sceneOff, useSceneEnabled } from '../api/scenePermissions';
import { useSharedPreferences } from '../theme/sharedPreferences';
import { useBookPreferences } from './useBookPreferences';
import {
  languageOverrides,
  serviceName,
  translationTarget,
  type TranslationTarget as Profile,
} from './translationPreferences';
import type { CloudBook } from '../api/types';
import type { FoliateBridge, FoliateTranslationMode as Mode } from './foliateBridge';

type Resume = 'manual' | 'cached' | 'automatic';
type Session = {
  provider?: string;
  sourceLang?: string;
  targetLang?: string;
  mode: Mode;
  resume: Resume;
  stacked: boolean;
  scope: string;
  cachedOnly: boolean;
};
const off: Session = { mode: 'off', resume: 'manual', stacked: false, scope: '', cachedOnly: false };

type Layout = { mode?: unknown; stacked?: unknown };
type Restore = { scope?: string; active?: boolean; resume?: Resume; layout?: Layout };
function restoreRecord(raw: string | null): Restore {
  try {
    const data = JSON.parse(raw ?? 'null');
    if (data && typeof data === 'object' && !Array.isArray(data)) return data;
  } catch {
    // Invalid records cannot authorize transmission.
  }
  return {};
}

// The existing book register owns mode/stacked. An ordinary bilingual layout
// is a cleared register. Only the matching edition's explicit grant can start it.
export function restoredTranslation(raw: string | null, profile?: Profile, layout?: Layout | null): Session {
  const saved = restoreRecord(raw);
  const result = { ...off, stacked: layout?.stacked === true };
  if (!profile?.scope || profile.scope !== saved.scope) return result;
  if (saved.resume !== 'cached' && saved.resume !== 'automatic') return result;
  const preferred = layout?.mode ?? 'bilingual';
  const mode: Mode = saved.active === true &&
    ['parallel', 'bilingual', 'translation-only', 'sentence'].includes(String(preferred))
    ? preferred as Mode : 'off';
  return {
    ...result,
    mode,
    scope: profile.scope,
    provider: profile.provider,
    resume: saved.resume,
    cachedOnly: mode !== 'off' && saved.resume === 'cached',
  };
}

export function useBookTranslation(
  book: CloudBook,
  bridge: RefObject<FoliateBridge | null>,
  ready: boolean,
  menu: boolean,
  setError: (message: string) => void,
) {
  const key = libraryStorageKey('epub-translation:' + JSON.stringify([book.bookKey, book.fileSha256]));
  const [session, setSession] = useState(off);
  const current = useRef(off);
  const [profile, setProfile] = useState<Profile>();
  const aiEnabled = useSceneEnabled('translate');
  const disabled = !aiEnabled && profile?.provider === 'ai';
  const bookPrefs = useBookPreferences(book);
  const shared = useSharedPreferences('translation');
  const { sourceLang, targetLang } = languageOverrides(shared.values);
  // Only a definitive negative response allows an edition-specific layout
  // (e.g. TXT converted to EPUB). Network errors and conflicts never do.
  const converted = bookPrefs.unverified && !!book.fileSha256;
  const layout = converted ? restoreRecord(cloudState.getItem(key)).layout : bookPrefs.values;
  const layoutRef = useRef(layout);
  layoutRef.current = layout;
  const preferred = layout?.mode as Mode | undefined;
  const fullService = serviceName(shared.values.fullTextTranslateService);
  const blocked = shared.conflicts.some((k) =>
    [
      'fullTextTranslateFrom',
      'fullTextTranslateTo',
      'translationRequirements',
      'fullTextTranslateService',
    ].includes(k),
  );
  const checked = shared.checked && !!book.fileSha256 && !blocked && (bookPrefs.enabled || converted);
  const load = useCallback(
    () =>
      translationTarget(book.bookKey, {
        ...(sourceLang ? { sourceLang } : {}),
        ...(targetLang ? { targetLang } : {}),
      }),
    [book.bookKey, sourceLang, targetLang],
  );
  const update = useCallback((next: Session) => {
    current.current = next;
    setSession(next);
  }, []);
  const saveRestore = useCallback((next: Session, editionLayout?: Layout) => {
    const saved: Restore = {};
    if (converted) saved.layout = editionLayout ?? layoutRef.current ?? undefined;
    if (next.resume !== 'manual' && next.scope) {
      saved.resume = next.resume;
      saved.scope = next.scope;
      saved.active = next.mode !== 'off';
    }
    if (Object.keys(saved).length) cloudState.setItem(key, JSON.stringify(saved));
    else if (cloudState.getItem(key) !== null) cloudState.removeItem(key);
  }, [key, converted]);
  const revokeGrant = useCallback((scope: string) => {
    // When the service changes, reverting its settings later must not revive
    // old permission to send content. Keep a converted book's actual layout.
    const saved = restoreRecord(cloudState.getItem(key));
    if (scope && saved.scope === scope) saveRestore(off, saved.layout);
  }, [key, saveRestore]);
  useEffect(() => onReaderStateChange((keys) => {
    if (!keys.includes(key)) return;
    const saved = restoreRecord(cloudState.getItem(key));
    const previous = current.current;
    const valid = saved.scope && previous.scope === saved.scope;
    // A grant edited elsewhere applies on next open. Never start sending a
    // chapter from this open window as a side effect of another browser.
    const resume = valid && (saved.resume === 'cached' || saved.resume === 'automatic')
      ? saved.resume : 'manual';
    const stop = previous.resume !== 'manual' && (!valid || !saved.active);
    update({
      ...previous, resume,
      ...(stop ? { mode: 'off', cachedOnly: false } :
        resume === 'cached' && previous.mode !== 'off' ? { cachedOnly: true } : {}),
    });
  }), [key, update]);

  useEffect(() => {
    if (!checked) {
      setProfile(undefined);
      if (current.current.mode !== 'off') update(off);
      return;
    }
    const previous = current.current;
    if (previous.scope && (previous.sourceLang !== sourceLang || previous.targetLang !== targetLang)) {
      // Revoke the running page before awaiting any profile request. A failed
      // request must never leave the old destination active.
      setProfile(undefined);
      revokeGrant(previous.scope);
      update({ ...off, stacked: previous.stacked });
      setError('翻译语言已变，请重新选择翻译模式。');
      return;
    }
    let live = true;
    const raw = cloudState.getItem(key);
    const granted = restoreRecord(raw).scope;
    if (!granted) return;
    const initial = current.current;
    void load()
      .then((target) => {
        if (!live || initial !== current.current || raw !== cloudState.getItem(key)) return;
        setProfile(target);
        if (target.scope !== granted) revokeGrant(granted);
        update({ ...restoredTranslation(raw, target, layoutRef.current), sourceLang, targetLang });
      })
      .catch(() => {
        if (live) setError('未能核对本书翻译设置，已暂停自动恢复。');
      });
    return () => {
      live = false;
    };
  }, [key, load, update, setError, checked, sourceLang, targetLang, revokeGrant]);

  useEffect(() => {
    if (!menu || !checked) return;
    setProfile(undefined);
    let live = true;
    void load()
      .then((target) => {
        if (!live) return;
        setProfile(target);
        if (current.current.scope && target.scope !== current.current.scope) {
          revokeGrant(current.current.scope);
          update({ ...off, stacked: current.current.stacked });
          setError('翻译设置已变，请重新选择翻译模式。');
        }
      })
      .catch((e) => {
        if (live) {
          setProfile(undefined);
          setError(e.message);
        }
      });
    return () => {
      live = false;
    };
  }, [menu, load, setError, update, checked, revokeGrant]);

  const stacked = session.mode === 'off' && checked ? layout?.stacked === true : session.stacked;
  const last = useRef(off);
  useEffect(() => {
    if (!ready || !bridge.current) return;
    const { mode, cachedOnly } = session;
    const reset =
      last.current.cachedOnly !== cachedOnly || last.current.scope !== session.scope || mode === 'off';
    last.current = session;
    void bridge.current
      .setTranslationMode(mode, reset, {
        title: '平行双语对照',
        stacked,
        cachedOnly,
        uncached: '尚无缓存',
        menu: '翻译选项',
        close: '关闭译文',
        returnTap: '改为点句翻译',
        loading: '正在翻译…',
        retry: '翻译失败，点击重试',
        empty: '当前页无待翻译句子',
      })
      .catch((e) => {
        if (current.current === session) setError(e.message);
      });
  }, [ready, bridge, session, setError, stacked]);

  const choose = async (mode: Mode, resumeNow = false) => {
    if (mode !== 'off' && (!profile || !checked)) return;
    setError('');
    const initial = current.current;
    const nextLayout = mode !== 'off' ? { mode, stacked } : layout;
    if (mode !== 'off' && !resumeNow && !converted) {
      if (!await bookPrefs.save({ mode, stacked })) {
        setError('未能保存本书翻译模式，请核对云库设置后重试。');
        return;
      }
      if (current.current !== initial) return;
    }
    const next: Session = {
      ...initial,
      mode,
      scope: profile?.scope ?? initial.scope,
      provider: profile?.provider,
      sourceLang,
      targetLang,
      stacked,
      cachedOnly: mode !== 'off' && initial.resume === 'cached' && !resumeNow,
    };
    if (!resumeNow) saveRestore(next, nextLayout ?? undefined);
    update(next);
  };
  const setStacked = useCallback(async (stacked: boolean) => {
    if (!checked) return;
    const nextLayout = {
      mode: current.current.mode !== 'off' ? current.current.mode : (preferred ?? 'bilingual'),
      stacked,
    };
    if (converted) saveRestore(current.current, nextLayout);
    else if (!await bookPrefs.save(nextLayout)) {
      setError('未能保存本书翻译排版，请重试。');
      return;
    }
    update({ ...current.current, stacked });
  }, [update, bookPrefs.save, preferred, converted, checked, saveRestore, setError]);
  const setResume = (resume: Resume) => {
    if (!profile || !checked) return;
    if (
      resume === 'automatic' &&
      !confirm(
        '《' +
          book.title +
          '》\n' +
          [
            profile.model || profile.provider,
            profile.host,
            profile.sourceLang + ' → ' + profile.targetLang,
          ].join(' · ') +
          '\n再次打开本书时，自动发送待译原文，可能产生费用。登录此云库的其他浏览器也会沿用。确认开启？',
      )
    )
      return;
    const stop = session.cachedOnly && resume !== 'cached';
    const next: Session = {
      ...session,
      resume,
      scope: profile.scope,
      provider: profile.provider,
      sourceLang,
      targetLang,
      cachedOnly: resume === 'cached' && session.mode !== 'off',
      ...(stop ? { mode: 'off' as const } : {}),
    };
    saveRestore(next);
    update(next);
  };
  const reset = useCallback(() => {
    setProfile(undefined);
    update({ ...off, stacked: current.current.stacked });
  }, [update]);
  const clear = async () => {
    if (!confirm('清除云库中《' + book.title + '》的翻译缓存，并关闭本书翻译？原文、译名表和笔记将保留。'))
      return;
    reset();
    try {
      await api.clearTranslateCache(book.bookKey);
      saveRestore(off);
      setError('已清除本书翻译缓存。');
    } catch (e) {
      setError('清除本书翻译缓存失败。' + (e as Error).message);
    }
  };
  return {
    bookConflicts: bookPrefs.conflicts,
    conflicts: shared.conflicts,
    session: { ...session, stacked },
    current,
    profile,
    disabled,
    choose,
    setStacked,
    setResume,
    reset,
    clear,
    preferred,
    fullService,
    message: disabled ? sceneOff('translate') : blocked
      ? '翻译偏好有不同版本，核对后可继续使用。'
      : shared.failed
        ? '无法核对翻译设置，请联网后重试。'
        : converted ? '本书排版与恢复设置随当前云库的这一版原件保存。' : bookPrefs.message,
  };
}

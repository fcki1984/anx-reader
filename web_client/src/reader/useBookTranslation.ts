import { useCallback, useEffect, useRef, useState, type RefObject } from 'react';
import { api, libraryStorageKey } from '../api/client';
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

// Opening a book alone never authorizes a model. A saved choice applies only
// to this library generation, original file, glossary and translation profile.
export function restoredTranslation(raw: string | null, profile?: Profile): Session {
  try {
    const saved = JSON.parse(raw ?? 'null');
    const result = { ...off, stacked: saved?.stacked === true };
    if (!profile?.scope || profile.scope !== saved?.scope) return result;
    if (saved.resume !== 'cached' && saved.resume !== 'automatic') return result;
    const mode: Mode = ['parallel', 'bilingual', 'translation-only', 'sentence'].includes(saved.mode)
      ? saved.mode
      : 'off';
    return {
      ...result,
      mode,
      scope: profile.scope,
      provider: profile.provider,
      resume: saved.resume,
      cachedOnly: mode !== 'off' && saved.resume === 'cached',
    };
  } catch {
    return off;
  }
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
  const preferred = bookPrefs.values?.mode as Mode | undefined;
  const fullService = serviceName(shared.values.fullTextTranslateService);
  const blocked = shared.conflicts.some((k) =>
    [
      'fullTextTranslateFrom',
      'fullTextTranslateTo',
      'translationRequirements',
      'fullTextTranslateService',
    ].includes(k),
  );
  const checked = shared.checked && !blocked;
  const load = useCallback(
    () =>
      translationTarget(book.bookKey, {
        ...(sourceLang ? { sourceLang } : {}),
        ...(targetLang ? { targetLang } : {}),
      }),
    [book.bookKey, sourceLang, targetLang],
  );
  const update = useCallback(
    (next: Session) => {
      current.current = next;
      setSession(next);
      try {
        localStorage.setItem(key, JSON.stringify(next));
      } catch {
        setError('浏览器无法保存本书翻译偏好。');
      }
    },
    [key, setError],
  );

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
      update({ ...off, stacked: previous.stacked });
      setError('翻译语言已变，请重新选择翻译模式。');
      return;
    }
    let live = true;
    let raw: string | null = null;
    try {
      raw = localStorage.getItem(key);
    } catch {
      return;
    }
    if (!raw) return;
    const initial = current.current;
    void load()
      .then((target) => {
        if (!live || initial !== current.current) return;
        setProfile(target);
        update({ ...restoredTranslation(raw, target), sourceLang, targetLang });
      })
      .catch(() => {
        if (live) setError('未能核对本书翻译设置，已暂停自动恢复。');
      });
    return () => {
      live = false;
    };
  }, [key, load, update, setError, checked, sourceLang, targetLang]);

  useEffect(() => {
    if (!menu || !checked) return;
    setProfile(undefined);
    let live = true;
    void load()
      .then((target) => {
        if (!live) return;
        setProfile(target);
        if (current.current.scope && target.scope !== current.current.scope) {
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
  }, [menu, load, setError, update, checked]);

  const savedStacked = bookPrefs.values?.stacked;
  const stacked =
    session.mode === 'off' && bookPrefs.enabled && !bookPrefs.saving && bookPrefs.revision
      ? savedStacked === true
      : session.stacked;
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

  const choose = (mode: Mode, resumeNow = false) => {
    if (mode !== 'off' && !profile) return;
    setError('');
    if (mode !== 'off' && !resumeNow) bookPrefs.save({ mode, stacked });
    update({
      ...session,
      mode,
      scope: profile?.scope ?? '',
      provider: profile?.provider,
      sourceLang,
      targetLang,
      stacked,
      cachedOnly: mode !== 'off' && session.cachedOnly && !resumeNow,
    });
  };
  const setStacked = useCallback(
    (stacked: boolean) => {
      bookPrefs.save({
        mode: current.current.mode !== 'off' ? current.current.mode : (preferred ?? 'bilingual'),
        stacked,
      });
      update({ ...current.current, stacked });
    },
    [update, bookPrefs.save, preferred],
  );
  const setResume = (resume: Resume) => {
    if (!profile) return;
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
          '\n再次打开本书时，自动发送待译原文，可能产生费用。仅在此浏览器生效。确认开启？',
      )
    )
      return;
    const stop = session.cachedOnly && resume !== 'cached';
    update({
      ...session,
      resume,
      scope: profile.scope,
      provider: profile.provider,
      sourceLang,
      targetLang,
      ...(stop ? { mode: 'off' as const, cachedOnly: false } : {}),
    });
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
        : bookPrefs.message,
  };
}

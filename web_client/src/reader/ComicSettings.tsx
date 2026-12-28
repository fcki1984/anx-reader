import { PreferenceConflicts } from '../components/PreferenceConflicts';
import { useState } from 'react';
import { useSharedPreferences } from '../theme/sharedPreferences';

export interface ComicPrefs {
  comicDefaultMode: 'ltr' | 'rtl' | 'strip';
  comicDefaultLayout: 'single' | 'split' | 'pair';
  comicDefaultTrim: boolean;
  comicDefaultWidth: number;
}

export function comicPrefs(p: Record<string, unknown>): ComicPrefs {
  return {
    comicDefaultMode:
      p.comicDefaultMode === 'rtl' || p.comicDefaultMode === 'strip' ? p.comicDefaultMode : 'ltr',
    comicDefaultLayout:
      p.comicDefaultLayout === 'pair' || p.comicDefaultLayout === 'split' ? p.comicDefaultLayout : 'single',
    comicDefaultTrim: p.comicDefaultTrim === true,
    comicDefaultWidth:
      typeof p.comicDefaultWidth === 'number'
        ? Math.min(100, Math.max(20, Math.round(p.comicDefaultWidth)))
        : 100,
  };
}

export function ComicSettings({
  prefs,
  edit,
}: {
  prefs: ComicPrefs;
  edit: (patch: Partial<ComicPrefs>) => void;
}) {
  const [width, setWidth] = useState<number>();
  const button =
    'flex-1 rounded-xl py-2 text-sm aria-pressed:bg-[var(--anx-primary-container)] aria-pressed:text-[var(--anx-on-primary-container)]';
  return (
    <div className="space-y-3">
      <div className="flex rounded-xl bg-[var(--anx-surface)]">
        {(
          [
            ['ltr', '从左到右'],
            ['rtl', '从右到左'],
            ['strip', '长条漫'],
          ] as const
        ).map(([v, label]) => (
          <button
            key={v}
            data-testid={'comic-mode-' + (v === 'strip' ? 'webtoon' : v)}
            className={button}
            aria-pressed={v === prefs.comicDefaultMode}
            onClick={() => edit({ comicDefaultMode: v })}
          >
            {label}
          </button>
        ))}
      </div>
      {prefs.comicDefaultMode !== 'strip' && (
        <div className="flex rounded-xl bg-[var(--anx-surface)]">
          {(
            [
              ['single', '单页'],
              ['split', '裁分半页'],
              ['pair', '双页'],
            ] as const
          ).map(([v, label]) => (
            <button
              key={v}
              data-testid={
                v === 'split' ? 'comic-split-btn' : v === 'pair' ? 'comic-mode-double' : 'comic-mode-single'
              }
              className={button}
              aria-pressed={v === prefs.comicDefaultLayout}
              onClick={() => edit({ comicDefaultLayout: v })}
            >
              {label}
            </button>
          ))}
        </div>
      )}
      <label className="flex items-center justify-between gap-2 text-sm">
        裁去纯白页边
        <input
          type="checkbox"
          checked={prefs.comicDefaultTrim}
          onChange={(e) => edit({ comicDefaultTrim: e.target.checked })}
        />
      </label>
      <label className="flex items-center gap-2 text-sm">
        画面宽度
        <input
          type="range"
          min="20"
          max="100"
          className="min-w-0 flex-1 accent-[var(--anx-primary)]"
          value={width ?? prefs.comicDefaultWidth}
          onChange={(e) => setWidth(Number(e.target.value))}
          onBlur={commit}
          onPointerUp={commit}
          onKeyUp={commit}
        />
        {width ?? prefs.comicDefaultWidth}%
      </label>
    </div>
  );
  function commit() {
    if (width !== undefined) {
      edit({ comicDefaultWidth: width });
      setWidth(undefined);
    }
  }
}

export function ComicDefaults() {
  const { values, save, ready, failed, conflicts } = useSharedPreferences('comicPdf');
  const prefs = comicPrefs(values);
  return (
    <section className="anx-panel space-y-3 p-4">
      <h3 className="font-semibold">默认阅读方式</h3>
      <PreferenceConflicts group="comicPdf" fields={conflicts} />
      {ready && (
        <>
          <div
            className="mx-auto flex h-24 gap-1"
            style={{
              width: prefs.comicDefaultWidth + '%',
              flexDirection:
                prefs.comicDefaultMode === 'strip'
                  ? 'column'
                  : prefs.comicDefaultMode === 'rtl'
                    ? 'row-reverse'
                    : 'row',
            }}
          >
            {[1, 2].map((n) => (
              <div
                key={n}
                className="grid flex-1 place-content-center rounded-lg border border-[var(--anx-outline-variant)] first:bg-[var(--anx-primary-container)]"
              >
                {n}
              </div>
            ))}
          </div>
          <ComicSettings prefs={prefs} edit={(patch) => void save({ ...patch }).catch(() => {})} />
        </>
      )}
      <p className="text-xs opacity-75">
        {failed
          ? '无法同步漫画设置，请检查连接后重试。'
          : '默认设置在此书库共享。单独为一本漫画调整过的项目保持原样。'}
      </p>
    </section>
  );
}

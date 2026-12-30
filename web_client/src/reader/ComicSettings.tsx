import { PreferenceConflicts } from '../components/PreferenceConflicts';
import { useState } from 'react';
import { useSharedPreferences } from '../theme/sharedPreferences';

export interface ComicPrefs {
  comicDefaultMode: 'ltr' | 'rtl' | 'strip';
  comicDefaultLayout: 'single' | 'split' | 'pair';
  comicDefaultTrim: boolean;
  comicDefaultWidth: number;
  comicAutoFlipSeconds: number;
}

export function comicPrefs(p: Record<string, unknown>): ComicPrefs {
  return {
    comicDefaultMode: p.comicDefaultMode === 'rtl' || p.comicDefaultMode === 'strip' ? p.comicDefaultMode : 'ltr',
    comicDefaultLayout:
      p.comicDefaultLayout === 'pair' || p.comicDefaultLayout === 'split' ? p.comicDefaultLayout : 'single',
    comicDefaultTrim: p.comicDefaultTrim === true,
    comicDefaultWidth:
      typeof p.comicDefaultWidth === 'number' ? Math.min(100, Math.max(20, Math.round(p.comicDefaultWidth))) : 100,
    comicAutoFlipSeconds:
      Number.isFinite(Number(p.comicAutoFlipSeconds)) &&
      Number(p.comicAutoFlipSeconds) >= 5 &&
      Number(p.comicAutoFlipSeconds) <= 3600
        ? Math.round(Number(p.comicAutoFlipSeconds))
        : 0,
  };
}

export function ComicSettings({ prefs, edit }: { prefs: ComicPrefs; edit: (patch: Partial<ComicPrefs>) => void }) {
  const [width, setWidth] = useState<number>();
  const [custom, setCustom] = useState(false);
  const [seconds, setSeconds] = useState<string>();
  const customMode = custom || ![0, 5, 10, 15, 30].includes(prefs.comicAutoFlipSeconds);
  const validSeconds =
    seconds === undefined ||
    (Number.isInteger(Number(seconds)) && Number(seconds) >= 5 && Number(seconds) <= 3600);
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
      {prefs.comicDefaultMode !== 'strip' && (
        <div className="flex flex-wrap items-center justify-between gap-2 text-sm">
          <span>自动翻页间隔</span>
          <div className="flex items-center gap-1">
            <select
              aria-label="漫画自动翻页间隔"
              value={customMode ? 'custom' : prefs.comicAutoFlipSeconds}
              onChange={(e) => {
                const next = e.target.value;
                setSeconds(undefined);
                setCustom(next === 'custom');
                if (next !== 'custom') edit({ comicAutoFlipSeconds: Number(next) });
              }}
              className="rounded-lg bg-[var(--anx-surface)] p-2"
            >
              <option value="0">关闭</option>
              {[5, 10, 15, 30].map((n) => (
                <option key={n} value={n}>
                  {n} 秒
                </option>
              ))}
              <option value="custom">自定义</option>
            </select>
            {customMode && (
              <>
                <input
                  aria-label="自定义翻页秒数"
                  type="number"
                  min="5"
                  max="3600"
                  step="1"
                  aria-invalid={!validSeconds}
                  value={seconds ?? (prefs.comicAutoFlipSeconds || '')}
                  placeholder="秒数"
                  onChange={(e) => setSeconds(e.target.value)}
                  onKeyDown={(e) => {
                    if (e.key === 'Enter' && validSeconds) e.currentTarget.blur();
                  }}
                  onBlur={() => {
                    if (validSeconds && seconds !== undefined) {
                      edit({ comicAutoFlipSeconds: Number(seconds) });
                      setSeconds(undefined);
                      setCustom(false);
                    }
                  }}
                  className="w-20 rounded-lg bg-[var(--anx-surface)] p-2"
                />
                秒
              </>
            )}
          </div>
          {customMode && (
            <p className="w-full text-xs" role="status">
              {validSeconds ? '可输入 5–3600 秒。' : '未保存，请输入 5–3600 之间的整数。'}
            </p>
          )}
        </div>
      )}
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

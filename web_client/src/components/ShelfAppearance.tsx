import { PreferenceConflicts } from '../components/PreferenceConflicts';
import { useRef, useState } from 'react';
import { modePatch, recentCount, shelfMode, shelfModes, type ShelfMode } from '../utils/cabinets';
import { useSharedPreferences } from '../theme/sharedPreferences';
import { shelfHome, shelfViews } from '../utils/shelf';

export function coverWidth(value?: unknown) {
  return typeof value === 'number' && value >= 80 && value <= 260 && value % 10 === 0 ? value : 120;
}

export function RecentCountSetting({ prefs }: { prefs: ReturnType<typeof useSharedPreferences> }) {
  const [draft, setDraft] = useState<string>();
  const [invalid, setInvalid] = useState(false);
  const latest = useRef(0);
  return (
    <div className="space-y-2">
      <div className="flex flex-wrap items-center justify-between gap-2">
        <strong className="font-medium">最近阅读</strong>
        <span className="text-xs opacity-75">书籍、漫画各自计算</span>
      </div>
      <label className="flex flex-wrap items-center gap-2">
        展示总数
        <input
          type="number"
          aria-label="最近阅读显示数量"
          min={0}
          max={Number.MAX_SAFE_INTEGER}
          step={1}
          placeholder="全部"
          aria-invalid={invalid}
          disabled={!prefs.ready || prefs.conflicts.includes('webShelfRecentCount')}
          className="ml-auto w-28 rounded-lg border border-[var(--anx-outline-variant)] bg-[var(--anx-surface)] p-2 text-base"
          value={draft ?? recentCount(prefs.values.webShelfRecentCount) ?? ''}
          onChange={(event) => {
            const field = event.currentTarget;
            const key = ++latest.current;
            const value = field.value === '' ? null : field.valueAsNumber;
            setDraft(field.value);
            const invalid = !field.validity.valid || (value !== null && recentCount(value) === undefined);
            setInvalid(invalid);
            if (invalid) return;
            void prefs
              .save({ webShelfRecentCount: value })
              .catch(() => {
                // The surrounding panel reports failed preference saves.
              })
              .finally(() => {
                if (key === latest.current) setDraft(undefined);
              });
          }}
        />
        本
      </label>
      {invalid && <p role="alert">请输入 0 或正整数，或者留空。</p>}
      <p className="text-xs opacity-75">留空显示全部，填 0 隐藏。每屏根据可用宽度显示 1 到 3 本。</p>
    </div>
  );
}

export function ShelfAppearance() {
  const prefs = useSharedPreferences('shelf');
  const [draftWidth, setDraftWidth] = useState<number>();
  const width = draftWidth ?? coverWidth(prefs.values.bookCoverWidth);
  const save = (field: string, value: unknown) =>
    void prefs.save({ [field]: value }).catch(() => {
      /* Displayed below. */
    });
  return (
    <section className="mt-5 space-y-3 border-t border-[var(--anx-outline-variant)] pt-4 text-sm">
      <h2 className="font-semibold">书架外观</h2>
      <PreferenceConflicts group="shelf" fields={prefs.conflicts} />
      <label className="flex flex-wrap items-center justify-between gap-2">
        默认书架
        <select
          disabled={!prefs.ready || prefs.saving || prefs.conflicts.includes('webShelfHome')}
          className="rounded-lg border border-[var(--anx-outline-variant)] bg-[var(--anx-surface)] p-2"
          value={shelfHome(prefs.values.webShelfHome)}
          onChange={(e) => save('webShelfHome', e.target.value)}
        >
          {Object.entries(shelfViews).map(([id, label]) => (
            <option key={id} value={id}>
              {label}
            </option>
          ))}
        </select>
      </label>
      <label className="flex flex-wrap items-center justify-between gap-2">
        浏览方式
        <select
          disabled={
            !prefs.ready ||
            prefs.saving ||
            prefs.conflicts.some((k) => k === 'webShelfCabinetMode' || k === 'bookshelfListView')
          }
          className="rounded-lg border border-[var(--anx-outline-variant)] bg-[var(--anx-surface)] p-2"
          value={shelfMode(prefs.values)}
          onChange={(e) => void prefs.save(modePatch(e.target.value as ShelfMode)).catch(() => {})}
        >
          {Object.entries(shelfModes).map(([id, label]) => (
            <option key={id} value={id}>
              {label}
            </option>
          ))}
        </select>
      </label>
      <RecentCountSetting prefs={prefs} />
      <label className="flex flex-wrap items-center gap-3">
        网格封面宽度
        <input
          aria-label="网格封面宽度"
          type="range"
          min={80}
          max={260}
          step={10}
          value={width}
          className="min-w-24 flex-1 accent-[var(--anx-primary)]"
          disabled={!prefs.ready || prefs.conflicts.includes('bookCoverWidth')}
          onChange={(e) => {
            const next = e.target.valueAsNumber;
            setDraftWidth(next);
            void prefs
              .save({ bookCoverWidth: next })
              .catch(() => {
                // The shared preferences query refreshes after a failed edit.
              })
              .finally(() => setDraftWidth((value) => (value === next ? undefined : value)));
          }}
        />
        <output>{width} px</output>
      </label>
      <p className="text-xs opacity-75">封面宽度随云库保存，实际大小随可用空间调整。</p>
      <fieldset disabled={!prefs.ready || prefs.saving} className="flex flex-wrap items-center gap-x-6 gap-y-2">
        <label className="flex items-center gap-2 whitespace-nowrap">
          文件夹封面
          <select
            className="rounded-lg border border-[var(--anx-outline-variant)] bg-[var(--anx-surface)] p-2"
            value={String(prefs.values.bookshelfFolderStyle ?? 'stacked')}
            onChange={(e) => save('bookshelfFolderStyle', e.target.value)}
          >
            <option value="stacked">叠放</option>
            <option value="grid2x2">四格</option>
          </select>
        </label>
        {(
          [
            ['showBookTitleOnDefaultCover', '默认封面显示书名', true],
            ['showAuthorOnDefaultCover', '默认封面显示作者', true],
            ['useOriginalCoverRatio', '完整显示封面原图', true],
            ['webShelfGridDescription', '网格显示两行简介', false],
          ] as const
        ).map(([field, label, initial]) => (
          <label key={field} className="flex min-h-10 items-center gap-2">
            <input
              type="checkbox"
              className="accent-[var(--anx-primary)]"
              checked={Boolean(prefs.values[field] ?? initial)}
              onChange={(e) => save(field, e.target.checked)}
            />
            {label}
          </label>
        ))}
      </fieldset>
      {prefs.failed && <p role="alert">书架外观未同步，请检查网络或核对冲突。</p>}
    </section>
  );
}

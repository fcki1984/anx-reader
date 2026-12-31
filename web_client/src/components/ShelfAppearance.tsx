import { PreferenceConflicts } from '../components/PreferenceConflicts';
import { useState } from 'react';
import { useSharedPreferences } from '../theme/sharedPreferences';
import { shelfHome, shelfViews } from '../utils/shelf';

export function coverWidth(value?: unknown) {
  return typeof value === 'number' && value >= 80 && value <= 260 && value % 10 === 0 ? value : 120;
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
            <option key={id} value={id}>{label}</option>
          ))}
        </select>
      </label>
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
            void prefs.save({ bookCoverWidth: next }).catch(() => {
              // The shared preferences query refreshes after a failed edit.
            }).finally(() => setDraftWidth((value) => value === next ? undefined : value));
          }}
        />
        <output>{width} px</output>
      </label>
      <p className="text-xs opacity-75">封面宽度随云库保存，实际大小随可用空间调整。</p>
      <fieldset
        disabled={!prefs.ready || prefs.saving}
        className="flex flex-wrap items-center gap-x-6 gap-y-2"
      >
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
            ['bookshelfListView', '列表书架', false],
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

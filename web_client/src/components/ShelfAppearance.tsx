import { PreferenceConflicts } from '../components/PreferenceConflicts';
import { useState } from 'react';
import { libraryStorageKey } from '../api/client';
import { useSharedPreferences } from '../theme/sharedPreferences';
import { shelfHome, shelfViews } from '../utils/shelf';

const widthKey = () => libraryStorageKey('bookCoverWidth');

export function coverWidth() {
  try {
    const n = Number(localStorage.getItem(widthKey()));
    if (n >= 80 && n <= 260 && n % 10 === 0) return n;
  } catch {
    // Storage may be disabled in this browser.
  }
  return 120;
}

export function ShelfAppearance() {
  const prefs = useSharedPreferences('shelf');
  const [width, setWidth] = useState(coverWidth);
  const [failed, setFailed] = useState(false);
  const save = (field: string, value: unknown) =>
    void prefs.save({ [field]: value }).catch(() => {
      /* Displayed below. */
    });
  return (
    <section className="mt-5 space-y-3 border-t border-[var(--anx-outline-variant)] pt-4 text-sm">
      <h2 className="font-semibold">书架外观</h2>
      <PreferenceConflicts group="shelf" fields={prefs.conflicts} />
      <label className="flex flex-wrap items-center justify-between gap-2">
        打开网页主页时显示
        <select
          disabled={!prefs.ready || prefs.saving || prefs.conflicts.includes('webShelfHome')}
          className="rounded-lg border border-[var(--anx-outline-variant)] bg-[var(--anx-surface)] p-2"
          value={shelfHome(prefs.values.webShelfHome)}
          onChange={(e) => save('webShelfHome', e.target.value)}
        >
          {Object.entries(shelfViews).map(([id, label]) => (
            <option key={id} value={id}>{id === 'book' ? '书架（仅书籍）' : label}</option>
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
          onChange={(e) => {
            setWidth(e.target.valueAsNumber);
            try {
              localStorage.setItem(widthKey(), e.target.value);
              setFailed(false);
            } catch {
              setFailed(true);
            }
          }}
        />
        <output>{width} px</output>
      </label>
      <p className="text-xs opacity-75">宽度只用于本浏览器的当前书库，实际大小随可用空间调整。</p>
      {failed && <p role="alert">浏览器无法保存宽度。</p>}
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
            ['useOriginalCoverRatio', '完整显示封面原图', false],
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

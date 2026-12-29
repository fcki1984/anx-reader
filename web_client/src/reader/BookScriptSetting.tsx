import { useEffect, useState } from 'react';
import { PreferenceConflicts } from '../components/PreferenceConflicts';
import { useSharedPreferences } from '../theme/sharedPreferences';

const field = 'epubIsolatedExercises';

// Check the current library on every open. Never promote the old browser-only
// grant or a cached value while the library request is still in flight.
export function useBookExercises() {
  const { checked, failed, values, conflicts } = useSharedPreferences('reading');
  const [enabled, setEnabled] = useState<boolean>();
  useEffect(() => {
    if (enabled === undefined && (checked || failed))
      setEnabled(checked && !failed && !conflicts.includes(field) && values[field] === true);
  }, [enabled, checked, failed, values, conflicts]);
  return enabled === true;
}

export function BookScriptSetting() {
  const prefs = useSharedPreferences('reading');
  const conflicts = prefs.conflicts.filter((key) => key === field);
  const [saveFailed, setSaveFailed] = useState(false);
  return (
    <div>
      <label className="flex items-center justify-between gap-4 py-2">
        允许 EPUB 运行脚本
        <input
          type="checkbox"
          checked={prefs.checked && !conflicts.length && prefs.values[field] === true}
          disabled={!prefs.checked || prefs.saving || !!conflicts.length}
          onChange={(e) => {
            setSaveFailed(false);
            void prefs.save({ [field]: e.currentTarget.checked }).catch(() => setSaveFailed(true));
          }}
        />
      </label>
      <p className="text-xs leading-relaxed text-[var(--anx-on-surface-variant)]">
        默认关闭。开启后，此云库的 EPUB 可在隔离环境中答题、展开提示，不加载联网脚本。书内脚本能读取你的作答，请勿输入敏感信息。随阅读偏好同步，下次开书生效。预览、导入和索引始终禁用。
      </p>
      <PreferenceConflicts group="reading" fields={conflicts} />
      {(saveFailed || (!prefs.ready && prefs.failed)) && (
        <p role="alert">
          无法确认云端设置。
          <button type="button" onClick={() => {
            setSaveFailed(false);
            void prefs.refresh();
          }}>重新读取</button>
        </p>
      )}
    </div>
  );
}

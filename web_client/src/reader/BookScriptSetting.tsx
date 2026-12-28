import { useState } from 'react';
import { libraryStorageKey } from '../api/client';

const key = () => libraryStorageKey('epub.allowScripts');

export function allowBookScripts() {
  try {
    return localStorage.getItem(key()) === '1';
  } catch {
    return false;
  }
}

export function BookScriptSetting() {
  const [enabled, setEnabled] = useState(allowBookScripts);
  const [failed, setFailed] = useState(false);
  return (
    <div>
      <label className="flex items-center justify-between gap-4 py-2">
        允许 EPUB 运行脚本
        <input
          type="checkbox"
          checked={enabled}
          onChange={(e) => {
            try {
              const value = e.currentTarget.checked;
              if (value) localStorage.setItem(key(), '1');
              else localStorage.removeItem(key());
              setEnabled(value);
              setFailed(false);
            } catch {
              setFailed(true);
            }
          }}
        />
      </label>
      <p className="text-xs leading-relaxed text-[var(--anx-on-surface-variant)]">
        支持书内答题、展开提示等基本互动，不加载联网脚本。仅在此浏览器的当前书库生效，重新打开书籍后应用。预览、导入和索引始终禁用。
      </p>
      {failed && <p role="alert">无法保存，请检查浏览器是否允许站点存储。</p>}
    </div>
  );
}

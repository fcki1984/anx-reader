import { useState } from 'react';
import {
  READER_PALETTES,
  resolveThemeTokens,
  type PaletteId,
  type AppPaletteId,
} from '../theme/readerPalette';

export function CustomPalette({
  id,
  apply,
  disabled,
}: {
  id: AppPaletteId;
  apply: (next: AppPaletteId) => void;
  disabled: boolean;
}) {
  const initial = READER_PALETTES[id as PaletteId]?.seed ?? id;
  const [picked, setPicked] = useState(initial.toLowerCase());
  return (
    <details className="mt-2">
      <summary className="cursor-pointer rounded-xl py-3 text-sm font-medium">
        自定义主题色 {id.startsWith('#') && id.toUpperCase()}
      </summary>
      <div className="flex flex-wrap items-center gap-3 text-sm">
        <input
          type="color"
          aria-label="选择主题色"
          value={picked}
          className="h-12 w-14 cursor-pointer"
          onChange={(e) => setPicked(e.target.value)}
        />
        <span>{picked.toUpperCase()}</span>
        <button
          className="anx-save ml-auto"
          disabled={disabled || initial.toLowerCase() === picked}
          onClick={() => apply(picked as AppPaletteId)}
        >
          应用主题色
        </button>
      </div>
      <div className="mt-2 grid grid-cols-2 gap-2">
        {[false, true].map((isDark) => {
          const t = resolveThemeTokens({
            paletteId: picked as AppPaletteId,
            isDark,
            eInk: false,
            trueDark: false,
          });
          return (
            <div
              key={String(isDark)}
              aria-label={(isDark ? '深色' : '浅色') + '预览'}
              className="rounded-xl p-3 text-sm"
              style={{ background: t.surface, color: t.onSurface }}
            >
              <strong style={{ color: t.primary }}>{isDark ? '深色' : '浅色'}</strong>
              <div className="mt-1">书架</div>
              <div style={{ color: t.onSurfaceVariant }}>最近阅读</div>
            </div>
          );
        })}
      </div>
    </details>
  );
}

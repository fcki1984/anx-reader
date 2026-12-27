import { useState } from 'react';
import { useSharedPreferences } from '../theme/sharedPreferences';
import { HIGHLIGHT_COLORS } from './readerStyle';

type Marks = { annotationType: 'underline' | 'highlight'; annotationColor: string };
export function useReadingMarks() {
  const { values, save } = useSharedPreferences('reading');
  const [pending, setPending] = useState<Partial<Marks>>({});
  const [error, setError] = useState('');
  const markType =
    pending.annotationType ?? (values.annotationType === 'underline' ? 'underline' : 'highlight');
  const raw = pending.annotationColor ?? values.annotationColor;
  const color = typeof raw === 'string' && /^[a-f0-9]{6}$/i.test(raw) ? raw.toUpperCase() : '66CCFF';
  const edit = async (patch: Partial<Marks>) => {
    setPending((old) => ({ ...old, ...patch }));
    try {
      await save(patch);
      setPending((old) => {
        const next = { ...old };
        if (patch.annotationType === old.annotationType) delete next.annotationType;
        if (patch.annotationColor === old.annotationColor) delete next.annotationColor;
        return next;
      });
      setError('');
    } catch {
      setError('标注偏好仅在本次阅读生效。');
    }
  };
  return {
    values,
    error,
    markType,
    color,
    setMarkType: (type: Marks['annotationType']) => void edit({ annotationType: type }),
    rememberColor: (hex: string) => {
      if (hex !== color) void edit({ annotationColor: hex });
    },
  };
}

export function markColors(hex: string) {
  const color = hex.replace(/^#/, '').toUpperCase();
  const selected = HIGHLIGHT_COLORS.find((c) => c.hex === color);
  if (selected) return HIGHLIGHT_COLORS;
  return /^[A-F0-9]{6}$/.test(color)
    ? [{ hex: color, label: '当前颜色' }, ...HIGHLIGHT_COLORS]
    : HIGHLIGHT_COLORS;
}

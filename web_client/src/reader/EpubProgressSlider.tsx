import { useRef, useState } from 'react';
import type { RelocatedPayload } from './foliateBridge';

export function EpubProgressSlider({
  location,
  initial,
  seek,
}: {
  location: RelocatedPayload | null;
  initial: number;
  seek: (fraction: number) => void;
}) {
  const pointer = useRef<number | null>(null);
  const [preview, setPreview] = useState<number>();
  const percentage = preview ?? location?.percentage ?? initial;
  const cancel = () => {
    pointer.current = null;
    setPreview(undefined);
  };
  return (
    <>
      <input
        aria-label="阅读进度"
        aria-valuetext={Math.round(percentage * 100) + '%'}
        type="range"
        min={0}
        max={1000}
        value={Math.round(percentage * 1000)}
        onPointerDown={(e) => {
          if (!e.isPrimary || e.button !== 0) return;
          pointer.current = e.pointerId;
        }}
        onChange={(e) => {
          const value = Number(e.currentTarget.value) / 1000;
          if (pointer.current === null) seek(value);
          else setPreview(value);
        }}
        onPointerUp={(e) => {
          if (pointer.current !== e.pointerId) return;
          if (preview !== undefined) seek(Number(e.currentTarget.value) / 1000);
          cancel();
        }}
        onLostPointerCapture={cancel}
        onPointerCancel={cancel}
        onBlur={cancel}
        className="h-1.5 min-w-0 flex-1 cursor-pointer accent-[var(--anx-primary)]"
      />
      <span
        className="w-24 text-right text-[12.5px] tabular-nums"
        style={{ color: 'var(--anx-on-surface-variant)' }}
      >
        {Math.round(percentage * 100)}%
        {preview === undefined && location?.chapterCurrentPage && location?.chapterTotalPages
          ? ` · ${location.chapterCurrentPage}/${location.chapterTotalPages}`
          : ''}
      </span>
    </>
  );
}

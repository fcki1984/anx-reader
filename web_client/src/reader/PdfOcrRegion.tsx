import { useRef, useState, type PointerEvent } from 'react';
import { ApiError, libraryUrl } from '../api/client';
import type { PdfRegionAnchor } from './locators';
import { requestOcr, type Engine } from './pdfOcrEngines';

export type Box = [number, number, number, number];
export function lineCrop([l, t, r, b]: Box): Box {
  return [Math.max(0, l - 0.004), Math.max(0, t - 0.004), Math.min(1, r + 0.004), Math.min(1, b + 0.004)];
}
export function pageImage(bookKey: string, page: number, sha?: string | null) {
  return libraryUrl(
    '/api/pdf/' +
      encodeURIComponent(bookKey) +
      '/thumbnail/' +
      page +
      (sha ? '?sha=' + encodeURIComponent(sha) : ''),
  );
}

export function OcrCrop({ url, box, alt }: { url: string; box: Box; alt: string }) {
  const [aspect, setAspect] = useState(0);
  const [failed, setFailed] = useState(false);
  const [left, top, right, bottom] = box;
  if (failed)
    return (
      <p role="alert">
        原图预览失败。
        <button className="underline" onClick={() => setFailed(false)}>
          重新加载
        </button>
      </p>
    );
  const ratio = (aspect * (right - left)) / (bottom - top);
  return (
    <div
      className="max-w-full overflow-hidden rounded border"
      style={{ width: ratio ? Math.min(560, ratio * 240) : '100%', aspectRatio: ratio || 4 }}
    >
      <img
        alt={alt}
        src={url}
        draggable={false}
        onLoad={(e) => setAspect(e.currentTarget.naturalWidth / e.currentTarget.naturalHeight)}
        onError={() => setFailed(true)}
        className="block max-w-none"
        style={{
          visibility: ratio ? 'visible' : 'hidden',
          width: 100 / (right - left) + '%',
          transform: 'translate(' + -100 * left + '%, ' + -100 * top + '%)',
        }}
      />
    </div>
  );
}

const clamp = (n: number) => Math.max(0, Math.min(1, n));
function position(e: PointerEvent<HTMLDivElement>) {
  const rect = e.currentTarget.getBoundingClientRect();
  return [clamp((e.clientX - rect.left) / rect.width), clamp((e.clientY - rect.top) / rect.height)];
}
export function region(pageNumber: number, [left, top, right, bottom]: Box): PdfRegionAnchor | undefined {
  if (
    ![left, top, right, bottom].every((v) => Number.isFinite(v) && v >= 0 && v <= 1) ||
    right - left < 0.002 ||
    bottom - top < 0.002
  )
    return;
  return { pageNumber, left, top, right, bottom };
}

export function OcrRegionPicker({
  url,
  page,
  area,
  onChange,
  disabled,
}: {
  url: string;
  page: number;
  area?: PdfRegionAnchor;
  onChange: (area?: PdfRegionAnchor) => void;
  disabled: boolean;
}) {
  const [failed, setFailed] = useState(false);
  const start = useRef<{ id: number; point: number[] } | null>(null);
  const [box, setBox] = useState<Box>(area ? [area.left, area.top, area.right, area.bottom] : [0, 0, 1, 1]);
  const move = (e: PointerEvent<HTMLDivElement>) => {
    if (start.current?.id !== e.pointerId || disabled) return;
    const [x, y] = start.current.point;
    const [u, v] = position(e);
    const next: Box = [Math.min(x, u), Math.min(y, v), Math.max(x, u), Math.max(y, v)];
    setBox(next);
    onChange(region(page, next));
  };
  return (
    <fieldset disabled={disabled} className="min-w-0 space-y-2">
      <legend className="text-sm font-semibold">第 {page} 页 · 框选区域</legend>
      <p className="text-xs">在原图上拖动，也可用下方百分比调整边界。坐标以原页左上角为起点。</p>
      {failed ? (
        <p role="alert">
          原图加载失败。
          <button className="underline" onClick={() => setFailed(false)}>
            重试
          </button>
        </p>
      ) : (
        <div
          className="relative touch-none select-none overflow-hidden rounded border cursor-crosshair"
          onPointerDown={(e) => {
            if (disabled || e.button !== 0 || !e.isPrimary) return;
            e.currentTarget.setPointerCapture(e.pointerId);
            start.current = { id: e.pointerId, point: position(e) };
            onChange(undefined);
          }}
          onPointerMove={move}
          onPointerCancel={() => {
            start.current = null;
            onChange(undefined);
          }}
          onPointerUp={(e) => {
            move(e);
            start.current = null;
          }}
        >
          <img
            className="block w-full pointer-events-none"
            draggable={false}
            src={url}
            alt={'第 ' + page + ' 页框选原图'}
            onError={() => setFailed(true)}
          />
          {area && (
            <div
              className="absolute border-2 pointer-events-none"
              style={{
                left: area.left * 100 + '%',
                top: area.top * 100 + '%',
                width: (area.right - area.left) * 100 + '%',
                height: (area.bottom - area.top) * 100 + '%',
                borderColor: 'var(--anx-primary)',
                boxShadow: '0 0 0 1000px #0006',
              }}
            />
          )}
        </div>
      )}
      <div className="grid grid-cols-2 gap-2">
        {['左', '上', '右', '下'].map((label, i) => (
          <label className="flex items-center gap-1" key={label}>
            {label}
            <input
              type="number"
              step="0.1"
              min={0}
              max={100}
              aria-label={label + '边界百分比'}
              className="min-w-0 flex-1 border rounded p-1"
              value={Number.isFinite(box[i]) ? Math.round(box[i] * 1000) / 10 : ''}
              onChange={(e) => {
                const next: Box = [...box];
                next[i] = e.target.valueAsNumber / 100;
                setBox(next);
                onChange(region(page, next));
              }}
            />
            %
          </label>
        ))}
      </div>
      {!area && (
        <p role="status" className="text-xs">
          请选择有效的区域，右边界应大于左边界，下边界应大于上边界。
        </p>
      )}
    </fieldset>
  );
}

export function ProofDiff({ before, after }: { before: string; after: string }) {
  const a = Array.from(before),
    b = Array.from(after);
  let start = 0,
    end = 0;
  while (start < a.length && start < b.length && a[start] === b[start]) start++;
  while (end < a.length - start && end < b.length - start && a[a.length - end - 1] === b[b.length - end - 1])
    end++;
  const line = (chars: string[], added: boolean) => (
    <p className="whitespace-pre-wrap break-words">
      {added ? '建议' : '原文'} · {chars.slice(0, start).join('')}
      <mark className={added ? 'bg-emerald-200 text-black' : 'bg-rose-200 text-black'}>
        {chars.slice(start, chars.length - end).join('')}
      </mark>
      {chars.slice(chars.length - end).join('')}
    </p>
  );
  return (
    <>
      {line(a, false)}
      {line(b, true)}
    </>
  );
}

export function QuickExtract({
  area,
  url,
  bookKey,
  sha,
  engine,
  allowCopy,
  busy,
  setBusy,
  refresh,
}: {
  area: PdfRegionAnchor;
  url: string;
  bookKey: string;
  sha?: string | null;
  engine: Engine;
  allowCopy: boolean;
  busy: boolean;
  setBusy: (busy: boolean) => void;
  refresh: () => unknown;
}) {
  const [result, setResult] = useState('');
  const [message, setMessage] = useState('');
  const [preview, setPreview] = useState(false);
  const { left, top, right, bottom, pageNumber } = area;
  const box: Box = [left, top, right, bottom];
  const extract = async (mode: 'text' | 'formula') => {
    if (
      !window.confirm(
        '将向 ' +
          engine.label +
          ' 发送第 ' +
          pageNumber +
          ' 页的框选图像，提取' +
          (mode === 'formula' ? '公式' : '文字') +
          '，可能产生费用。继续吗？',
      )
    )
      return;
    setBusy(true);
    setResult('');
    setMessage('正在提取…');
    try {
      const answer = await requestOcr<{ text: string }>(bookKey, pageNumber, {
        sha, scope: engine.scope, engine: 'vision', area: box, extract: mode,
      });
      setResult(answer.text);
      setMessage(mode === 'formula' ? '公式 · LaTeX' : '提取的文字');
    } catch (error) {
      setMessage(error instanceof ApiError ? error.message : '提取失败，请检查网络和文字识别模型。');
      void refresh();
    } finally {
      setBusy(false);
    }
  };
  return (
    <div className="space-y-2 w-full">
      <p className="text-xs">仅临时预览，不写入本页识别结果或人工校正。确认后只发送下方区域。</p>
      <div onLoadCapture={() => setPreview(true)} onErrorCapture={() => setPreview(false)}>
        <OcrCrop url={url} box={box} alt="将发送的框选区域" />
      </div>
      <div className="flex flex-wrap gap-2">
        <button
          className="border rounded p-2"
          disabled={busy || !preview}
          onClick={() => void extract('text')}
        >
          提取文字
        </button>
        <button
          className="border rounded p-2"
          disabled={busy || !preview}
          onClick={() => void extract('formula')}
        >
          提取公式
        </button>
      </div>
      {message && <p role="status">{message}</p>}
      {result && (
        <>
          <pre className="max-h-52 overflow-auto whitespace-pre-wrap break-words">{result}</pre>
          {allowCopy && (
            <button
              className="underline"
              onClick={async () => {
                try {
                  await navigator.clipboard.writeText(result);
                  setMessage('已复制');
                } catch {
                  setMessage('复制失败，请选择上方文字后手动复制。');
                }
              }}
            >
              复制提取结果
            </button>
          )}
        </>
      )}
    </div>
  );
}

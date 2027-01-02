import { useImperativeHandle, useLayoutEffect, useRef, useState, type RefObject } from 'react';
import { X } from 'lucide-react';
import { pageTurns, scanTransform, type ComicRotation } from './comicImage';

const control =
  'min-h-9 pointer-coarse:min-h-11 pointer-coarse:min-w-11 rounded-lg px-2 bg-[var(--anx-surface)] aria-pressed:bg-[var(--anx-primary-container)] aria-pressed:text-[var(--anx-on-primary-container)]';
const clamp = (n: number, min: number, max: number) => Math.max(min, Math.min(n, max));
type Point = { x: number; y: number };

type Props = {
  viewport: RefObject<HTMLDivElement | null>;
  move: RefObject<((dx: number, dy: number) => void) | null>;
  page: number;
  choose: (n: number) => void;
  rotation?: ComicRotation;
  url: string;
  ready: boolean;
  full: boolean;
  toggleFull: () => void;
  close: () => void;
  size: { w: number; h: number };
  factor: number;
  diameter: number;
  setFactor: (n: number) => void;
  setDiameter: (n: number) => void;
};

export function ComicLens({
  viewport,
  move,
  page,
  choose,
  rotation,
  url,
  ready,
  full,
  toggleFull,
  close,
  size,
  factor,
  diameter,
  setFactor,
  setDiameter,
}: Props) {
  const glass = useRef<HTMLDivElement>(null);
  const image = useRef<HTMLImageElement>(null);
  const focus = useRef<Point | null>(null);
  const [dimensions, setDimensions] = useState<{ url: string; width: number; height: number }>();
  const [failed, setFailed] = useState('');
  const [retry, setRetry] = useState(0);
  const [fit, setFit] = useState<'page' | 'width' | 'pixels'>('page');
  const turns = pageTurns(rotation, page);
  const loaded = dimensions?.url === url;
  const w = loaded ? (turns % 2 ? dimensions.height : dimensions.width) : 0;
  const h = loaded ? (turns % 2 ? dimensions.width : dimensions.height) : 0;
  const pageWidth = w && h ? Math.min(size.w, (size.h * w) / h) : size.w;
  const [choices, setChoices] = useState<number[]>([]);
  // Measure the actual rotated display image. Its rect includes the margins
  // and both halves of a split original, unlike the visible tile around it.
  function position(point = focus.current) {
    const root = viewport.current,
      lens = glass.current,
      img = image.current;
    if (!root || !lens || !img || !ready || full) return;
    const rect = root.getBoundingClientRect();
    const x = clamp(point?.x ?? rect.width / 2, 0, rect.width);
    const y = clamp(point?.y ?? rect.height / 2, 0, rect.height);
    let closest = Infinity;
    let target: { n: number; center: Point; source: DOMRect } | undefined;
    for (const tile of root.querySelectorAll<HTMLElement>('[data-comic-page]')) {
      const scan = tile.querySelector('img');
      if (!scan?.naturalWidth) continue;
      const bounds = tile.getBoundingClientRect();
      const left = Math.max(0, bounds.left - rect.left),
        right = Math.min(rect.width, bounds.right - rect.left);
      const top = Math.max(0, bounds.top - rect.top),
        bottom = Math.min(rect.height, bounds.bottom - rect.top);
      if (right <= left || bottom <= top) continue;
      const n = Number(tile.dataset.comicPage);
      const center = { x: clamp(x, left, right), y: clamp(y, top, bottom) };
      const distance = Math.hypot(center.x - x, center.y - y);
      if (!point && n === page) {
        center.x = (left + right) / 2;
        center.y = (top + bottom) / 2;
      } else if (distance >= closest) continue;
      closest = distance;
      target = { n, center, source: scan.getBoundingClientRect() };
      if (!point && n === page) break;
    }
    lens.hidden = !target || target.n !== page;
    if (!target) return;
    focus.current = point ? { x, y } : target.center;
    if (target.n !== page) return choose(target.n);
    const { center, source } = target;
    const r = Math.max(1, Math.min(diameter / 2, rect.width * 0.24, rect.height / 2 - 6));
    const width = source.width * factor,
      height = source.height * factor;
    // Keep the glass on screen while letting the sampled point reach the edges.
    const inset = (delta: number, extent: number) =>
      extent < r * 2 ? r - extent / 2 : r - clamp(delta * factor, r, extent - r);
    Object.assign(lens.style, {
      width: 2 * r + 'px',
      height: 2 * r + 'px',
      left: clamp(center.x - r, 6, rect.width - r * 2 - 6) + 'px',
      top: clamp(center.y - r, 6, rect.height - r * 2 - 6) + 'px',
    });
    Object.assign(img.style, {
      width: (turns % 2 ? height : width) + 'px',
      height: (turns % 2 ? width : height) + 'px',
      left: inset(center.x + rect.left - source.left, width) + 'px',
      top: inset(center.y + rect.top - source.top, height) + 'px',
    });
  }
  useImperativeHandle(move, () => (dx, dy) => {
    const { x, y } = focus.current ?? { x: size.w / 2, y: size.h / 2 };
    position({ x: x + dx, y: y + dy });
  });
  useLayoutEffect(() => {
    if (!ready) focus.current = null;
    position();
    const el = viewport.current!;
    if (full || !ready) return;
    function drag(e: PointerEvent) {
      if (e.pointerType !== 'mouse' && !el.hasPointerCapture(e.pointerId)) return;
      const rect = el.getBoundingClientRect();
      position({ x: e.clientX - rect.left, y: e.clientY - rect.top });
    }
    function down(e: PointerEvent) {
      if (e.button !== 0 || !e.isPrimary || (e.target as Element).closest('button')) return;
      el.setPointerCapture(e.pointerId);
      drag(e);
    }
    const scroll = () => position();
    el.addEventListener('pointermove', drag);
    el.addEventListener('pointerdown', down);
    el.addEventListener('scroll', scroll);
    return () => {
      el.removeEventListener('pointermove', drag);
      el.removeEventListener('pointerdown', down);
      el.removeEventListener('scroll', scroll);
    };
  });

  // Snapshot once per spread. On a narrow strip the picker itself can
  // push the last visible page off screen and would then hide itself again.
  useLayoutEffect(() => {
    if (full && ready) {
      const root = viewport.current!;
      const rect = root.getBoundingClientRect();
      setChoices(
        Array.from(root.querySelectorAll<HTMLElement>('[data-comic-page]'))
          .filter((tile) => {
            const bounds = tile.getBoundingClientRect();
            return bounds.bottom > rect.top && bounds.top < rect.bottom && tile.querySelector('img')?.naturalWidth;
          })
          .map((tile) => Number(tile.dataset.comicPage)),
      );
    } else {
      setChoices([]);
    }
  }, [viewport, full, ready]);
  const pixels = (
    <img
      key={url + retry}
      ref={image}
      alt={full ? `第 ${page} 页原图` : ''}
      draggable={false}
      className="pointer-events-none absolute left-0 top-0 max-w-none origin-top-left select-none"
      src={url}
      style={{
        transform: scanTransform(turns),
        ...(full && {
          width: turns % 2 && w ? (100 * h) / w + '%' : '100%',
          height: turns % 2 && h ? (100 * w) / h + '%' : '100%',
        }),
      }}
      onLoad={({ currentTarget: scan }) => {
        setDimensions({ url, width: scan.naturalWidth, height: scan.naturalHeight });
        setFailed('');
      }}
      onError={() => {
        setDimensions(undefined);
        setFailed(url);
      }}
    />
  );
  return (
    <>
      {ready &&
        (full ? (
          <div
            key={page}
            className="absolute inset-x-0 top-0 z-[5] flex overflow-auto overscroll-contain bg-black"
            style={{ height: size.h }}
          >
            <div
              className="relative m-auto shrink-0 overflow-hidden"
              data-comic-original={page}
              style={{
                width: fit === 'page' ? pageWidth : fit === 'width' || !w ? '100%' : w,
                aspectRatio: w ? w / h : 1,
              }}
            >
              {pixels}
            </div>
          </div>
        ) : (
          <div
            key="glass"
            ref={glass}
            data-comic-lens={page}
            aria-hidden="true"
            className="pointer-events-none absolute z-[5] overflow-hidden rounded-full bg-[var(--anx-surface)]"
            style={{ boxShadow: '0 0 0 2px #fffdf6, 0 0 0 4px #243638, 0 7px 18px #0005' }}
          >
            {pixels}
            {!loaded && (
              <span className="absolute inset-0 grid place-items-center text-xs text-[var(--anx-on-surface)]">
                {failed === url ? '原图加载失败' : '读取原图…'}
              </span>
            )}
          </div>
        ))}
      <aside
        aria-label="放大镜工具"
        className="z-10 flex max-h-[40%] shrink-0 flex-wrap items-center justify-center gap-1 overflow-y-auto bg-[var(--anx-surface-container)] px-1 py-1 text-xs text-[var(--anx-on-surface)]"
      >
        <strong className="px-1">
          第 {page} 页 · {full ? '整张原图' : '局部原图'}
          {turns > 0 && ` · ${turns * 90}°`}
        </strong>
        {ready && failed === url && (
          <button
            className={control}
            onClick={() => {
              setFailed('');
              setRetry(retry + 1);
            }}
          >
            重试加载原图
          </button>
        )}
        {full ? (
          <>
            {loaded ? (
              <span>
                {w} × {h} 像素
              </span>
            ) : (
              <span role="status">{failed === url ? '原图加载失败' : '正在读取原图…'}</span>
            )}
            {choices.length > 1 && (
              <div role="group" aria-label="选择原图" className="flex gap-1 overflow-x-auto">
                {choices.map((n) => (
                  <button
                    key={n}
                    className={control + ' shrink-0'}
                    aria-pressed={page === n}
                    aria-label={`选择第 ${n} 页原图`}
                    onClick={() => {
                      focus.current = null;
                      choose(n);
                    }}
                  >
                    第 {n} 页
                  </button>
                ))}
              </div>
            )}
            {(
              [
                ['page', '适页'],
                ['width', '适宽'],
                ['pixels', '原始尺寸'],
              ] as const
            ).map(([key, name]) => (
              <button key={key} className={control} aria-pressed={fit === key} onClick={() => setFit(key)}>
                {name}
              </button>
            ))}
          </>
        ) : (
          <>
            {size.w > 720 && <span className="mr-2 opacity-75">移动镜面或按方向键查看局部</span>}
            <div className="flex gap-1" role="group" aria-label="放大倍率">
              {[2, 2.5, 3].map((n) => (
                <button
                  key={n}
                  className={control + ' min-w-10'}
                  aria-pressed={factor === n}
                  onClick={() => setFactor(n)}
                >
                  {n}×
                </button>
              ))}
            </div>
            <label className="flex items-center gap-1 px-1">
              镜面
              <input
                type="range"
                aria-label="镜面直径"
                min={100}
                max={182}
                step={2}
                value={diameter}
                onChange={(e) => setDiameter(Number(e.target.value))}
                className="w-20 accent-[var(--anx-primary)]"
              />
            </label>
          </>
        )}
        <button className={control} onClick={toggleFull} disabled={!ready}>
          {full ? '返回放大镜' : '查看整张原图'}
        </button>
        <button className={control} title="关闭放大镜" aria-label="关闭放大镜" onClick={close}>
          <X size={17} />
        </button>
      </aside>
    </>
  );
}

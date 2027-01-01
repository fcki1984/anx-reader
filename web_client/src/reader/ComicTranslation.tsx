import { useEffect, useLayoutEffect, useRef, useState, type PointerEvent, type ReactNode } from 'react';
import { useQuery } from '@tanstack/react-query';
import { X } from 'lucide-react';
import { ApiError, requestJson } from '../api/client';
import { cloudState } from '../api/cloudState';
import { requireScene, sceneOff, useSceneEnabled } from '../api/scenePermissions';
import type { CloudBook } from '../api/types';
import { TranslationLanguages } from '../components/TranslationLanguages';
import { useSharedPreferences } from '../theme/sharedPreferences';
import { scanTransform } from './comicImage';
import './comicTranslation.css';

type Box = [number, number, number, number];
type Bubble = { text: string; source?: string; box?: Box; sourceBox?: Box };
type Props = {
  book: CloudBook;
  page: number;
  turns: number;
  pair: number[];
  stripPicker?: ReactNode;
  previewOnly: boolean;
  translatePage: () => void;
  choose: (page: number) => void;
  url: string;
  close: () => void;
};

const button =
  'min-h-10 rounded-xl px-3 text-sm bg-[var(--anx-surface)] disabled:opacity-50 aria-pressed:bg-[var(--anx-primary-container)] aria-pressed:text-[var(--anx-on-primary-container)]';
const errorText = (error: unknown) =>
  error instanceof ApiError ? error.message : '无法连接云库，请重新打开。';

type Placement = '位置不明' | '空间不足' | '位置重叠' | '图中已显示';

// Mirror comicDisplaySize after cropping. These are the dimensions of the
// image sent to the vision service, independent of CSS zoom or device DPI.
function sendSize([left, top, right, bottom]: Box) {
  const width = right - left, height = bottom - top;
  if (width <= 0 || height <= 0) return '';
  const scale = Math.min(1, 8192 / Math.max(width, height), Math.sqrt(4000000 / (width * height)));
  const pixels = `${width} × ${height}`;
  if (scale === 1) return `原图像素 ${pixels}，按原尺寸发送。`;
  return `原图像素 ${pixels}，取出所选范围后缩至 ${Math.max(1, Math.floor(width * scale))} × ${Math.max(1, Math.floor(height * scale))} 发送。`;
}

// Lay out normalized positions inside the actual crop after rotation.
// Resizing or switching fit modes only reflows the local preview.
function ComicLabels({ bubbles, crop, w, h, onLayout }: {
  bubbles: Bubble[]; crop: Box; w: number; h: number; onLayout: (status: Placement[]) => void;
}) {
  const layer = useRef<HTMLDivElement>(null);
  useLayoutEffect(() => {
    const node = layer.current!;
    const layout = () => {
      const { width, height } = node.getBoundingClientRect();
      const bounds = ([l, t, r, b]: Box): Box => [l * width, t * height, r * width, b * height];
      const cap = Math.max(14, Math.min(24, Math.round(node.parentElement!.clientWidth * 0.044)));
      const used: Box[] = [];
      const status = bubbles.map<Placement>((bubble) => bubble.box ? '空间不足' : '位置不明');
      const ink = bubbles.flatMap((bubble) => (bubble.sourceBox ? [bounds(bubble.sourceBox)] : []));
      for (const label of node.querySelectorAll('span')) {
        const index = Number(label.dataset.bubble);
        const { box, sourceBox } = bubbles[index];
        label.style.visibility = 'hidden';
        if (!box) continue;
        const [l, t, r, b] = bounds(box);
        let spaces: Box[] = [[l, t, r, b]];
        if (sourceBox) {
          const [x, y, endX, endY] = bounds(sourceBox);
          spaces = [
            [l, Math.max(t, endY), r, b],
            [l, t, r, Math.min(b, y)],
            [Math.max(l, endX), t, r, b],
            [l, t, Math.min(r, x), b],
          ];
        }
        // Measure the browser's real line breaking, including mixed scripts.
        // Never clip a sentence or shrink it to unreadable type.
        let best: { rect: Box; size: number } | undefined;
        for (const [left, top, right, bottom] of spaces) {
          const pad = Math.max(2, Math.min(right - left, bottom - top) * 0.07);
          const available = right - left - 2 * pad;
          const room = bottom - top - 2 * pad;
          let min = (best?.size ?? 11) + 1;
          let max = Math.min(cap, Math.floor(room / 1.28));
          if (available < min || max < min) continue;
          label.style.width = available + 'px';
          while (min <= max) {
            const size = Math.floor((min + max) / 2);
            label.style.fontSize = size + 'px';
            const actual = label.getBoundingClientRect().height;
            const y = top + (bottom - top - actual) / 2;
            const rect: Box = [left + pad, y, right - pad, y + actual];
            const overlaps = ([x1, y1, x2, y2]: Box) =>
              rect[0] < x2 && rect[2] > x1 && rect[1] < y2 && rect[3] > y1;
            if (
              actual > room ||
              label.scrollWidth > label.clientWidth ||
              ink.some(overlaps)
            ) {
              max = size - 1;
            } else if (used.some(overlaps)) {
              status[index] = '位置重叠';
              max = size - 1;
            } else {
              best = { rect, size };
              min = size + 1;
            }
          }
        }
        if (!best) continue;
        // Don't fit a second translation into the same balloon if the
        // model returned duplicate or overlapping positions.
        used.push([l, t, r, b]);
        status[index] = '图中已显示';
        const [left, top, right] = best.rect;
        Object.assign(label.style, {
          left: left + 'px',
          top: top + 'px',
          width: right - left + 'px',
          fontSize: best.size + 'px',
          visibility: 'visible',
        });
      }
      onLayout(status);
    };
    const observer = new ResizeObserver(layout);
    observer.observe(node);
    document.fonts.addEventListener('loadingdone', layout);
    layout();
    return () => {
      observer.disconnect();
      document.fonts.removeEventListener('loadingdone', layout);
    };
  }, [bubbles, onLayout]);
  return (
    <div
      ref={layer}
      aria-hidden="true"
      className="comic-translation-labels"
      style={{
        left: (crop[0] / w) * 100 + '%',
        top: (crop[1] / h) * 100 + '%',
        width: ((crop[2] - crop[0]) / w) * 100 + '%',
        height: ((crop[3] - crop[1]) / h) * 100 + '%',
      }}
    >
      {bubbles.map(
        ({ text, box }, i) =>
          box && (
            <span key={i} data-bubble={i} dir="auto">
              {text}
            </span>
          ),
      )}
    </div>
  );
}

export function ComicTranslation({ book, page, pair, turns, choose, url, close, stripPicker, previewOnly, translatePage }: Props) {
  const dialog = useRef<HTMLDialogElement>(null);
  const sending = useRef<AbortController | null>(null);
  useEffect(() => {
    const el = dialog.current!;
    el.showModal();
    return () => {
      sending.current?.abort();
      el.close();
    };
  }, []);
  const ocr = useSceneEnabled('ocr'),
    translate = useSceneEnabled('translate');
  const disabled = !ocr ? sceneOff('ocr') : !translate ? sceneOff('translate') : '';
  const model = useQuery({
    queryKey: ['comicTranslationModel'],
    queryFn: ({ signal }) =>
      requestJson<{ label: string; scope: string }>('/api/comics/translation', { signal }),
    enabled: !disabled && !previewOnly,
    retry: false,
    refetchOnMount: 'always',
    refetchOnWindowFocus: false,
  });
  const { values } = useSharedPreferences('translation');
  const [language, setLanguage] = useState<string>();
  const target = language ?? ((typeof values.translateTo === 'string' && values.translateTo) || 'zh-CN');
  const [size, setSize] = useState<[number, number]>([0, 0]);
  const [w, h] = size;
  const [fit, setFit] = useState<'width' | 'page' | 'pixels'>();
  const mode = fit ?? (h > 2 * w ? 'width' : 'page');
  const [pan, setPan] = useState(false);
  const [placements, setPlacements] = useState<Placement[]>([]);
  const [skipped, setSkipped] = useState(0);
  const [crop, setCrop] = useState(false);
  const [selection, setSelection] = useState<Box>();
  const box: Box | undefined = crop ? selection : [0, 0, w, h];
  const anchor = useRef<{ id: number; x: number; y: number } | null>(null);
  const [pending, setPending] = useState(false);
  const [error, setError] = useState('');
  const [result, setResult] = useState<Bubble[]>();
  const [original, setOriginal] = useState(false);
  const selecting = crop && !pan && !result && !pending;
  const ready =
    !previewOnly &&
    w &&
    h &&
    box &&
    box[2] > box[0] &&
    box[3] > box[1] &&
    !disabled &&
    !pending &&
    model.data &&
    !model.isError &&
    !model.isFetching;
  function point(event: PointerEvent<HTMLDivElement>) {
    const rect = event.currentTarget.getBoundingClientRect();
    return {
      x: Math.round(w * Math.max(0, Math.min(1, (event.clientX - rect.left) / rect.width))),
      y: Math.round(h * Math.max(0, Math.min(1, (event.clientY - rect.top) / rect.height))),
    };
  }
  function drag(event: PointerEvent<HTMLDivElement>) {
    const start = anchor.current;
    if (!start || start.id !== event.pointerId) return;
    const { x, y } = point(event);
    setSelection([Math.min(start.x, x), Math.min(start.y, y), Math.max(start.x, x), Math.max(start.y, y)]);
  }
  async function send() {
    if (!ready || !box || !model.data || sending.current || anchor.current) return;
    const controller = new AbortController();
    sending.current = controller;
    setPending(true);
    setError('');
    try {
      await cloudState.flush();
      controller.signal.throwIfAborted();
      requireScene('ocr');
      requireScene('translate');
      const answer = await requestJson<{ bubbles: Bubble[]; skipped?: number }>(
        '/api/comics/' + encodeURIComponent(book.bookKey) + '/translate/' + (page - 1),
        {
          method: 'POST',
          signal: controller.signal,
          body: JSON.stringify({
            confirm: true,
            sha: book.fileSha256,
            turns,
            size,
            box,
            target,
            scope: model.data.scope,
          }),
        },
      );
      controller.signal.throwIfAborted();
      setSkipped(answer.skipped ?? 0);
      setResult(answer.bubbles);
      setOriginal(false);
    } catch (e) {
      if (controller.signal.aborted) return;
      setError(errorText(e));
      if (e instanceof ApiError && e.code === 'changed_service') void model.refetch();
    } finally {
      sending.current = null;
      setPending(false);
    }
  }
  return (
    <dialog
      ref={dialog}
      aria-label={previewOnly ? '高清原图' : '漫画翻译'}
      onCancel={close}
      className="m-auto max-h-[96dvh] w-[min(96vw,62rem)] overflow-y-auto rounded-2xl bg-[var(--anx-surface-container)] text-sm text-[var(--anx-on-surface)] backdrop:bg-black/70"
    >
      <header className="sticky top-0 z-10 flex flex-wrap items-center gap-2 bg-[var(--anx-surface-container)] p-2">
        <h2 className="mr-auto px-1 font-semibold">{previewOnly ? '高清原图' : '漫画翻译'} · 第 {page} 页{turns > 0 && ` · ${turns * 90}°`}</h2>
        {result && (
          <button className={button} onClick={() => setOriginal(!original)}>
            {original ? '查看译文' : '查看原图'}
          </button>
        )}
        <div className="flex gap-2 max-sm:order-last max-sm:w-full" role="group" aria-label="原图缩放">
          {([['page', '适页'], ['width', '适宽'], ['pixels', '原始尺寸']] as const).map(([key, name]) => (
            <button key={key} className={button} aria-pressed={mode === key} onClick={() => setFit(key)}>
              {name}
            </button>
          ))}
        </div>
        <button aria-label={previewOnly ? '关闭高清原图' : '关闭漫画翻译'} className={button} onClick={close}>
          <X size={18} />
        </button>
      </header>
      {!pending && !result && stripPicker}
      <div className="grid grid-cols-[minmax(0,1fr)] items-start gap-3 p-3 pt-0 md:grid-cols-[minmax(0,1fr)_18rem]">
        <div className="max-h-[60dvh] overflow-auto rounded-lg bg-black/70 md:max-h-[80dvh]">
          <div
            className="comic-translation-image relative mx-auto overflow-hidden select-none"
            style={{
              width: mode === 'pixels' && w ? w : mode === 'width' || !w ? '100%' : `min(100%, calc(var(--preview-height) * ${w / h}))`,
              aspectRatio: w ? `${w} / ${h}` : '1',
              touchAction: selecting ? 'none' : 'auto',
              cursor: selecting ? 'crosshair' : undefined,
            }}
            data-comic-translation={previewOnly ? undefined : page}
            data-comic-original={page}
            onPointerDown={(event) => {
              if (!selecting || !w || event.button !== 0 || !event.isPrimary) return;
              event.currentTarget.setPointerCapture(event.pointerId);
              anchor.current = { id: event.pointerId, ...point(event) };
              setSelection(undefined);
            }}
            onPointerMove={drag}
            onPointerUp={(event) => {
              if (anchor.current?.id !== event.pointerId) return;
              drag(event);
              anchor.current = null;
            }}
            onLostPointerCapture={(event) => {
              if (anchor.current?.id !== event.pointerId) return;
              anchor.current = null;
              setSelection(undefined);
            }}
          >
            <img
              src={url}
              alt={`第 ${page} 页原图`}
              draggable={false}
              className="pointer-events-none absolute top-0 left-0 max-w-none origin-top-left"
              style={{
                width: turns % 2 && w ? (100 * h) / w + '%' : '100%',
                height: turns % 2 && h ? (100 * w) / h + '%' : '100%',
                transform: scanTransform(turns),
              }}
              onLoad={({ currentTarget: img }) =>
                setSize(
                  turns % 2 ? [img.naturalHeight, img.naturalWidth] : [img.naturalWidth, img.naturalHeight],
                )
              }
              onError={() => {
                setSize([0, 0]);
                setSelection(undefined);
                setError('原图加载失败，请重新打开。');
              }}
            />
            {w > 0 && crop && box && !result && (
              <div
                className="pointer-events-none absolute border-2 border-white outline-2 outline-blue-500"
                style={{
                  left: (box[0] / w) * 100 + '%',
                  top: (box[1] / h) * 100 + '%',
                  width: ((box[2] - box[0]) / w) * 100 + '%',
                  height: ((box[3] - box[1]) / h) * 100 + '%',
                  boxShadow: '0 0 0 100vmax #0008',
                }}
              />
            )}
            {box && result && !original && <ComicLabels bubbles={result} crop={box} w={w} h={h} onLayout={setPlacements} />}
          </div>
        </div>
        <div className="min-w-0 space-y-3 [overflow-wrap:anywhere]">
          {pair.length === 2 && (
            <div className="flex flex-wrap gap-2">
              {pair.map((n, i) => (
                <button
                  key={n}
                  className={button}
                  aria-pressed={n === page}
                  disabled={pending}
                  onClick={() => choose(n)}
                >
                  {i ? '右页' : '左页'} · 第 {n} 页
                </button>
              ))}
            </div>
          )}
          {previewOnly ? (
            <>
              <p>{w ? `原图 ${w} × ${h} 像素` : '正在读取原图…'}</p>
              <p>可切换到原始尺寸查看细节，滚动查看其他区域。查看原图不会调用 AI。</p>
              {error && <p role="alert">{error}</p>}
              <button className={button} disabled={!w} onClick={translatePage}>翻译这张图</button>
            </>
          ) : result ? (
            <>
              {!original &&
                (result.length ? (
                  <>
                    <h3 className="font-semibold">原文与译文</h3>
                    <p className="text-xs opacity-80">
                      图上位置仅供参考。译文用透明背景显示，放不下或没有可靠位置时请看下方对照。
                    </p>
                    {skipped > 0 && <p role="alert">模型另有 {skipped} 项缺少有效译文，可重新框选核对。</p>}
                    <ol className="space-y-3" aria-label="原文与译文">
                      {result.map(({ text, source }, i) => (
                        <li key={i} className="whitespace-pre-wrap">
                          <div className="mb-1 text-xs opacity-80">
                            {i + 1} · {placements[i]}{placements[i] && placements[i] !== '图中已显示' && '，仅在这里显示'}
                          </div>
                          {source && (
                            <p dir="auto" className="opacity-75">
                              {source}
                            </p>
                          )}
                          <p dir="auto" className="text-base leading-relaxed">
                            {text}
                          </p>
                        </li>
                      ))}
                    </ol>
                  </>
                ) : (
                  <p>未识别到文字，可尝试框选气泡。</p>
                ))}
              <button className={button} onClick={() => setResult(undefined)}>
                重新选择范围
              </button>
            </>
          ) : (
            <fieldset className="space-y-3" disabled={pending}>
              <div className="flex flex-wrap gap-2">
                <button className={button} aria-pressed={!crop} onClick={() => setCrop(false)}>
                  整张原图
                </button>
                <button className={button} aria-pressed={crop} onClick={() => { setCrop(true); setPan(false); }}>
                  手动框选
                </button>
              </div>
              {crop && (
                <>
                  <p>{pan ? '移动到需要的区域后，点「继续框选」。' : '在图上拖动框选，重新拖动可改选。只发送框内图像。'}</p>
                  <div className="flex flex-wrap gap-2">
                    <button className={button} aria-pressed={pan} onClick={() => setPan(!pan)}>
                      {pan ? '继续框选' : '移动原图'}
                    </button>
                    <button className={button} disabled={!selection} onClick={() => setSelection(undefined)}>清除选区</button>
                  </div>
                </>
              )}
              {w > 0 && box && box[2] > box[0] && box[3] > box[1] && (
                <p className="text-xs tabular-nums" role="status">{sendSize(box)}</p>
              )}
              <label className="flex flex-wrap items-center gap-2">
                译为
                <select
                  className="max-w-full rounded-lg bg-[var(--anx-surface)] p-2"
                  value={target}
                  onChange={(e) => setLanguage(e.target.value)}
                >
                  <TranslationLanguages value={target} />
                </select>
              </label>
              {disabled || model.isError ? (
                <p role="alert">{disabled || errorText(model.error)}</p>
              ) : (
                model.data && (
                  <p>
                    将第 {page} 页{crop ? '框内图像' : '整页图像'}发送给文字识别模型 {model.data.label}
                    ，可能产生费用。译文仅在本次预览中显示。
                  </p>
                )
              )}
              {model.isError && !disabled && (
                <button className={button} onClick={() => void model.refetch()}>
                  重新读取模型
                </button>
              )}
              {error && <p role="alert">{error}</p>}
              <button
                className="min-h-11 w-full rounded-xl bg-[var(--anx-primary)] px-3 text-[var(--anx-on-primary)] disabled:opacity-50"
                onClick={send}
                disabled={!ready}
              >
                {pending ? '正在翻译…' : crop ? '确认发送选区并翻译' : '确认发送整页并翻译'}
              </button>
            </fieldset>
          )}
        </div>
      </div>
    </dialog>
  );
}

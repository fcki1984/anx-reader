import { useEffect, useRef, useState, type PointerEvent } from 'react';
import { useQuery } from '@tanstack/react-query';
import { X } from 'lucide-react';
import { ApiError, requestJson } from '../api/client';
import { cloudState } from '../api/cloudState';
import { requireScene, sceneOff, useSceneEnabled } from '../api/scenePermissions';
import type { CloudBook } from '../api/types';
import { TranslationLanguages } from '../components/TranslationLanguages';
import { useSharedPreferences } from '../theme/sharedPreferences';
import { scanTransform } from './comicImage';

type Box = [number, number, number, number];
type Bubble = { text: string; source?: string; box?: Box };
type Props = {
  book: CloudBook;
  page: number;
  turns: number;
  pair: number[];
  choose: (page: number) => void;
  url: string;
  close: () => void;
};

const button =
  'min-h-10 rounded-xl px-3 text-sm bg-[var(--anx-surface)] disabled:opacity-50 aria-pressed:bg-[var(--anx-primary-container)] aria-pressed:text-[var(--anx-on-primary-container)]';
const errorText = (error: unknown) => (error instanceof ApiError ? error.message : '无法连接云库，请重新打开。');

export function ComicTranslation({ book, page, pair, turns, choose, url, close }: Props) {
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
    queryFn: ({ signal }) => requestJson<{ label: string; scope: string }>('/api/comics/translation', { signal }),
    enabled: !disabled,
    retry: false,
    refetchOnMount: 'always',
    refetchOnWindowFocus: false,
  });
  const { values } = useSharedPreferences('translation');
  const [language, setLanguage] = useState<string>();
  const target = language ?? ((typeof values.translateTo === 'string' && values.translateTo) || 'zh-CN');
  const [size, setSize] = useState<[number, number]>([0, 0]);
  const [w, h] = size;
  const [wide, setWide] = useState(false);
  const [crop, setCrop] = useState(false);
  const [selection, setSelection] = useState<Box>();
  const box: Box | undefined = crop ? selection : [0, 0, w, h];
  const anchor = useRef<{ id: number; x: number; y: number } | null>(null);
  const [pending, setPending] = useState(false);
  const [error, setError] = useState('');
  const [result, setResult] = useState<Bubble[]>();
  const [original, setOriginal] = useState(false);
  const selecting = crop && !result && !pending;
  const ready =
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
      const answer = await requestJson<{ bubbles: Bubble[] }>(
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
      aria-label="漫画翻译"
      onCancel={close}
      className="m-auto max-h-[96dvh] w-[min(96vw,62rem)] overflow-y-auto rounded-2xl bg-[var(--anx-surface-container)] text-sm text-[var(--anx-on-surface)] backdrop:bg-black/70"
    >
      <header className="sticky top-0 z-10 flex flex-wrap items-center gap-2 bg-[var(--anx-surface-container)] p-2">
        <h2 className="mr-auto px-1 font-semibold">漫画翻译 · 第 {page} 页</h2>
        {result && (
          <button className={button} onClick={() => setOriginal(!original)}>
            {original ? '查看译文' : '查看原图'}
          </button>
        )}
        <button className={button} onClick={() => setWide(!wide)}>
          {wide ? '适页' : '适宽'}
        </button>
        <button aria-label="关闭漫画翻译" className={button} onClick={close}>
          <X size={18} />
        </button>
      </header>
      <div className="grid items-start gap-3 p-3 pt-0 md:grid-cols-[minmax(0,1fr)_18rem]">
        <div className="max-h-[60dvh] overflow-auto rounded-lg bg-black/70 md:max-h-[80dvh]">
          <div
            className="relative mx-auto overflow-hidden select-none"
            style={{
              width: wide || !w ? '100%' : `min(100%, ${(58 * w) / h}dvh)`,
              aspectRatio: w ? `${w} / ${h}` : '1',
              touchAction: selecting ? 'none' : 'auto',
              cursor: selecting ? 'crosshair' : undefined,
            }}
            data-comic-translation={page}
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
                setSize(turns % 2 ? [img.naturalHeight, img.naturalWidth] : [img.naturalWidth, img.naturalHeight])
              }
              onError={() => setError('原图加载失败，请重新打开。')}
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
            {box &&
              !original &&
              result?.map((bubble, i) => {
                if (!bubble.box) return null;
                const [l, t, r, b] = bubble.box;
                return (
                  <span
                    key={i}
                    className="absolute overflow-hidden rounded-lg border border-black/60 bg-white px-0.5 text-center text-xs leading-tight text-black [overflow-wrap:anywhere]"
                    style={{
                      left: ((box[0] + (box[2] - box[0]) * l) / w) * 100 + '%',
                      top: ((box[1] + (box[3] - box[1]) * t) / h) * 100 + '%',
                      width: (((box[2] - box[0]) * (r - l)) / w) * 100 + '%',
                      height: (((box[3] - box[1]) * (b - t)) / h) * 100 + '%',
                    }}
                  >
                    {i + 1} {bubble.text}
                  </span>
                );
              })}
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
          {result ? (
            <>
              {!original &&
                (result.length ? (
                  <>
                    <p className="text-xs opacity-80">气泡位置可能有误，按编号核对原文与译文。</p>
                    <ol className="list-decimal space-y-2 pl-6">
                      {result.map(({ text, source }, i) => (
                        <li key={i}>
                          {source && <p className="text-xs opacity-75">{source}</p>}
                          {text}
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
                <button className={button} aria-pressed={crop} onClick={() => setCrop(true)}>
                  手动框选
                </button>
              </div>
              {crop && <p>在图上拖动框选，重新拖动可改选。只发送框内图像。</p>}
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

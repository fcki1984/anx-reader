import { PreferenceConflicts } from '../components/PreferenceConflicts';
import { useEffect, useRef, useState } from 'react';
import { useQuery } from '@tanstack/react-query';
import {
  basicFonts,
  cardFont,
  cardImage,
  cloudFonts,
  fields,
  fontWire,
  selectedFont,
  templates,
} from './ExcerptShareModalAssets';
import { useSharedPreferences } from '../theme/sharedPreferences';
import { libraryStorageKey } from '../api/client';
import { pill, primary, ShelfDialog } from './ShelfDialogs';

interface ExcerptShareModalProps {
  bookTitle: string;
  author: string;
  chapter: string;
  quote: string;
  allowCopy?: boolean;
  onClose: () => void;
}

const palettes = [
  ['白纸', '#ffffff', '#000000'],
  ['暖棕', '#302c1c', '#f6d995'],
  ['米黄', '#ffecb3', '#000000'],
  ['青灰', '#37474f', '#ffffff'],
  ['樱粉', '#fce4ec', '#000000'],
  ['靛蓝', '#1a237e', '#ffffff'],
];

function previousOptions() {
  // Read pre-sync cards without copying browser-only patterns into native indices.
  try {
    const raw = JSON.parse(localStorage.getItem(libraryStorageKey('excerpt.card')) ?? 'null');
    if (
      Array.isArray(raw) &&
      raw.length === 4 &&
      raw.every((n, i) => Number.isInteger(n) && n >= 0 && n < [4, 3, 6, 3][i])
    )
      return raw as number[];
  } catch {
    /* optional */
  }
}

// Preview and download share a single bitmap. Measure the actual browser
// font and wrap the attribution too, including long titles without spaces.
function render(
  canvas: HTMLCanvasElement,
  { quote, bookTitle, author, chapter }: ExcerptShareModalProps,
  [template, , color, bg]: number[],
  face: string,
  texture?: HTMLImageElement,
) {
  const ctx = canvas.getContext('2d');
  if (!ctx) return false;
  const width = 960,
    margin = 84,
    lineHeight = 64;
  const [, paper, ink] = palettes[color];
  const bodyFont = '36px ' + face,
    sourceFont = '27px ' + face;
  function wrap(text: string, face: string) {
    ctx!.font = face;
    const lines: string[] = [];
    for (const paragraph of text.split(/\r?\n/)) {
      let line = '';
      for (const char of paragraph) {
        if (ctx!.measureText(line + char).width > width - margin * 2) {
          lines.push(line);
          line = '';
        }
        line += char;
      }
      lines.push(line);
    }
    return lines;
  }
  if (quote.length + bookTitle.length + author.length + chapter.length > 16000) return false;
  const lines = wrap(quote, bodyFont);
  const source = wrap([bookTitle, author, chapter].filter(Boolean).join(' · '), sourceFont);
  const top = template === 0 ? 152 : 88;
  const bottom = top + lines.length * lineHeight;
  const height = bottom + 116 + source.length * 46;
  if (height > 14000) return false;
  canvas.width = width;
  canvas.height = height;
  ctx.fillStyle = paper;
  ctx.fillRect(0, 0, width, height);
  ctx.fillStyle = ink;
  if (texture) {
    const scale = Math.max(width / texture.width, height / texture.height);
    const w = texture.width * scale,
      h = texture.height * scale;
    ctx.globalAlpha = (template === 2 ? 200 : 100) / 255;
    ctx.drawImage(texture, (width - w) / 2, (height - h) / 2, w, h);
    ctx.globalAlpha = 1;
  } else if (bg >= 8) {
    ctx.globalAlpha = 0.08;
    for (let i = top - 14; i < height; i += lineHeight) ctx.fillRect(0, i, width, 2);
    if (bg === 9) for (let i = 32; i < width; i += lineHeight) ctx.fillRect(i, 0, 2, height);
    ctx.globalAlpha = 1;
  }
  ctx.textBaseline = 'top';
  if (template === 0) {
    ctx.font = '128px serif';
    ctx.fillText('“', margin, 42);
  } else if (template === 2) {
    ctx.strokeStyle = ink;
    ctx.lineWidth = 2;
    ctx.strokeRect(26, 26, width - 52, height - 52);
  } else if (template === 3) {
    ctx.fillRect(0, 0, 22, height);
  }
  ctx.font = bodyFont;
  lines.forEach((s, i) => ctx.fillText(s, margin, top + i * lineHeight));
  if (template !== 1) ctx.fillRect(margin, bottom + 4, template === 3 ? 125 : width - 2 * margin, 2);
  ctx.font = sourceFont;
  if (template !== 3) ctx.textAlign = 'right';
  source.forEach((s, i) => ctx.fillText(s, template === 3 ? margin : width - margin, bottom + 48 + i * 46));
  return true;
}

export function ExcerptShareModal(props: ExcerptShareModalProps) {
  const { bookTitle, author, chapter, quote, onClose, allowCopy = true } = props;
  const ref = useRef<HTMLCanvasElement>(null);
  const prefs = useSharedPreferences('notes');
  const scope = libraryStorageKey('excerpt.card');
  const assets = useQuery({ queryKey: ['assets', 'font', scope], queryFn: cloudFonts, retry: false });
  const [legacy] = useState(previousOptions);
  const { values, conflicts } = prefs;
  const fonts = [...basicFonts, ...(assets.data ?? [])];
  const fontId =
    values.excerptShareFont == null && legacy
      ? ['serif', 'system', 'monospace'][legacy[1]]
      : selectedFont(values.excerptShareFont);
  if (fontId === 'serif' || fontId === 'monospace')
    fonts.push({ id: fontId, label: fontId === 'serif' ? '衬线（旧版）' : '等宽（旧版）', url: '' });
  const missing = !fonts.some((f) => f.id === fontId);
  if (missing) fonts.push({ id: fontId, label: assets.isPending ? '正在查找字体…' : '字体未就绪', url: '' });
  const font = fonts.findIndex((f) => f.id === fontId);
  const template = Math.max(
    0,
    templates.indexOf(String(values.excerptShareTemplate ?? templates[legacy?.[0] ?? 0])),
  );
  const color = Number(values.excerptShareColorIndex ?? legacy?.[2] ?? 0);
  const bg = Number(values.excerptShareBgimgIndex ?? (legacy ? (legacy[3] ? 7 + legacy[3] : 0) : 1));
  const options = [template, font, color, bg];
  const settings = [
    ['模板', ['经典', '简洁', '雅致', '现代']],
    ['字体', fonts.map((f) => f.label)],
    ['配色', palettes.map((p) => p[0])],
    [
      '背景',
      [
        '纯色',
        ...Array.from({ length: 7 }, (_, i) => '背景 ' + (i + 1)),
        ...(bg >= 8 ? ['横纹（旧版）', '方格（旧版）'] : []),
      ],
    ],
  ] as const;
  const [error, setError] = useState('');
  function choose(i: number, n: number) {
    const value = i === 0 ? templates[n] : i === 1 ? fontWire(fonts[n].id) : n;
    setError('');
    void prefs
      .save({ [fields[i]]: value })
      .catch(() => setError('未能保存分享偏好，请核对网络或处理冲突。'));
  }
  const loadingPrefs = !prefs.ready && !prefs.failed && navigator.onLine;
  const fontUrl = loadingPrefs ? '' : fonts[font].url;
  const [face, setFace] = useState<{ url: string; family: string }>();
  useEffect(() => {
    setFace(undefined);
    if (!fontUrl) return;
    const controller = new AbortController();
    let installed: FontFace | undefined;
    void cardFont(fontUrl, controller.signal)
      .then((f) => {
        if (!f || controller.signal.aborted) return;
        document.fonts.add(f);
        installed = f;
        setFace({ url: fontUrl, family: f.family });
      })
      .catch(() => {
        if (!controller.signal.aborted) setFace({ url: fontUrl, family: '' });
      });
    return () => {
      controller.abort();
      if (installed) document.fonts.delete(installed);
    };
  }, [fontUrl]);
  const family = fontUrl
    ? face?.url === fontUrl
      ? face.family
      : undefined
    : fontId === 'monospace' || fontId === 'serif'
      ? fontId
      : 'sans-serif';
  const [background, setBackground] = useState<{ index: number; image?: HTMLImageElement }>();
  useEffect(() => {
    let live = true;
    if (loadingPrefs) return;
    void cardImage(bg)
      .then((image) => {
        if (live) setBackground({ index: bg, image });
      })
      .catch(() => {
        if (live) setBackground({ index: bg });
      });
    return () => {
      live = false;
    };
  }, [bg, loadingPrefs]);
  const waiting =
    loadingPrefs || background?.index !== bg || family === undefined || (missing && assets.isFetching);

  const [file, setFile] = useState<File>();
  const [message, setMessage] = useState('');
  const formattedText = `「${quote}」\n\n—— ${bookTitle}${author ? ` · ${author}` : ''}${chapter ? `（${chapter}）` : ''}`;
  useEffect(() => {
    let live = true;
    const canvas = ref.current!;
    setFile(undefined);
    setMessage('');
    if (waiting) {
      canvas.hidden = true;
      return;
    }
    const ready = render(canvas, props, options, family || 'sans-serif', background?.image);
    canvas.hidden = !ready;
    if (!ready) setMessage(allowCopy ? '无法生成图片，请缩短摘录或复制全文。' : '无法生成图片，请缩短摘录。');
    else
      canvas.toBlob((blob) => {
        if (!live) return;
        if (blob) setFile(new File([blob], 'anx-excerpt.png', { type: 'image/png' }));
        else setMessage(allowCopy ? '图片生成失败，可复制摘录文本。' : '图片生成失败。');
      }, 'image/png');
    return () => {
      live = false;
    };
  }, [bookTitle, author, chapter, quote, template, color, bg, family, background, waiting, allowCopy]);
  function download() {
    if (!file) return;
    const a = document.createElement('a');
    a.href = URL.createObjectURL(file);
    a.download = file.name;
    a.click();
    window.setTimeout(() => URL.revokeObjectURL(a.href), 30000);
  }
  async function copy() {
    try {
      await navigator.clipboard.writeText(formattedText);
      setMessage('已复制摘录');
    } catch {
      setMessage('无法复制，请检查剪贴板权限。');
    }
  }
  return (
    <ShelfDialog title="摘录分享卡" close={onClose}>
      <div className="max-h-[48dvh] overflow-auto rounded-xl border border-[var(--anx-outline-variant)]">
        <canvas className="w-full" ref={ref} role="img" aria-label={formattedText} />
      </div>
      <div className="my-3 grid grid-cols-2 gap-2">
        {settings.map(([label, choices], i) => (
          <label className="flex items-center gap-2" key={label}>
            {label}
            <select
              className={pill + ' min-w-0 flex-1'}
              aria-label={'摘录' + label}
              value={options[i]}
              disabled={!prefs.ready || prefs.saving || conflicts.includes(fields[i])}
              onChange={(e) => choose(i, Number(e.target.value))}
            >
              {choices.map((name, n) => (
                <option
                  value={n}
                  key={n}
                  disabled={
                    (i === 3 && n >= 8) ||
                    (i === 1 && ((n === font && missing) || ['serif', 'monospace'].includes(fonts[n].id)))
                  }
                >
                  {name}
                </option>
              ))}
            </select>
          </label>
        ))}
      </div>
      {waiting && <p role="status">正在生成图片…</p>}
      {fields.some((f) => conflicts.includes(f)) && (
        <PreferenceConflicts group="notes" fields={conflicts.filter((f) => f.startsWith('excerptShare'))} />
      )}
      {!waiting && (missing || family === '') && (
        <p role="status">所选字体不可用，暂用系统字体。已保留原选择。</p>
      )}
      {!waiting && bg > 0 && bg <= 7 && !background?.image && <p role="status">背景未能加载，暂用纯色。</p>}
      {(error || prefs.failed) && <p role="alert">{error || '分享偏好暂不可用，仍可生成图片。'}</p>}
      {message && <p role="status">{message}</p>}
      <div className="mt-3 flex flex-wrap justify-end gap-2">
        <button className={pill} onClick={onClose}>
          关闭
        </button>
        {allowCopy && (
          <button className={pill} onClick={() => void copy()}>
            复制摘录文本
          </button>
        )}
        {file && !prefs.saving && !waiting && navigator.canShare?.({ files: [file] }) && (
          <button
            className={pill}
            onClick={() =>
              void navigator.share({ files: [file] }).catch((e) => {
                if (e.name !== 'AbortError') setMessage('无法分享，请下载图片。');
              })
            }
          >
            分享图片
          </button>
        )}
        <button className={primary} disabled={!file || waiting || prefs.saving} onClick={download}>
          下载 PNG
        </button>
      </div>
    </ShelfDialog>
  );
}

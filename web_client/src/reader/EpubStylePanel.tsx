import { fontFormats } from '../theme/fonts';
import { PreferenceConflicts } from '../components/PreferenceConflicts';
import { useReadingMarks, markColors } from './useReadingMarks';
import { ReadingInfoSettings } from './ReadingInfo';
import { useState } from 'react';
import { useQuery, useQueryClient } from '@tanstack/react-query';
import { Check, Upload, X } from 'lucide-react';
import { api, requestJson } from '../api/client';
import { useAnxTheme } from '../theme/ThemeContext';
import { READER_PALETTES } from '../theme/readerPalette';
import { DEFAULT_READER_STYLE, PAPER_PRESETS, safeCss } from './readerStyle';
import { nativeColor, useEpubStyle, webColor } from './useEpubStyle';

const field =
  'w-full min-w-0 rounded-xl border border-[var(--anx-outline-variant)] bg-[var(--anx-surface)] px-3 py-2';
const action =
  'rounded-xl bg-[var(--anx-primary-container)] px-3 py-2 text-[var(--anx-on-primary-container)]';
const scales = [
  ['fontSize', '字号', 0.5, 3, 0.05, 'em'],
  ['fontWeight', '字重', 100, 900, 50, ''],
  ['lineHeight', '行距', 0, 3, 0.05, ''],
  ['letterSpacing', '字距', -3, 7, 0.1, 'px'],
  ['paragraphSpacing', '段距', 0, 5, 0.1, 'em'],
  ['textIndent', '首行缩进', -0.5, 8, 0.5, 'em'],
  ['headingFontSize', '标题倍率', 0.5, 2, 0.05, ''],
  ['sideMargin', '左右边距', 0, 20, 1, '%'],
  ['topMargin', '上边距', 0, 200, 2, 'px'],
  ['bottomMargin', '下边距', 0, 200, 2, 'px'],
  ['columnThreshold', '自动分栏宽度', 400, 1200, 10, 'px'],
  ['bgimgBlur', '背景模糊', 0, 20, 0.5, 'px'],
  ['bgimgOpacity', '背景不透明度', 0.1, 1, 0.05, ''],
] as const;
const papers = Object.values(READER_PALETTES);
const codeThemes = [
  'off',
  'default',
  'github',
  'one-light',
  'material-light',
  'vs-dark',
  'one-dark',
  'dracula',
  'material-dark',
  'nord',
  'night-owl',
  'solarized-dark',
  'atom-dark',
];

function MarkDefaults() {
  const marks = useReadingMarks();
  const colors = new Set([
    '66CCFF',
    'FF0000',
    '00FF00',
    'EB3BFF',
    'FFD700',
    ...markColors(marks.color).map((c) => c.hex),
  ]);
  return (
    <details className="space-y-3">
      <summary className="cursor-pointer py-2 font-medium">选文标记</summary>
      <label className="flex items-center gap-2">
        <span className="shrink-0">默认方式</span>
        <select
          className={field}
          aria-label="默认标注方式"
          value={marks.markType}
          onChange={(e) => marks.setMarkType(e.target.value === 'underline' ? 'underline' : 'highlight')}
        >
          <option value="highlight">高亮</option>
          <option value="underline">划线</option>
        </select>
      </label>
      <div className="flex flex-wrap gap-2">
        {[...colors].map((hex) => (
          <button
            type="button"
            className="size-6 rounded-full border"
            key={hex}
            aria-label={'默认标注颜色 #' + hex}
            aria-pressed={marks.color === hex}
            style={{
              backgroundColor: '#' + hex,
              outline: marks.color === hex ? '2px solid currentColor' : undefined,
            }}
            onClick={() => marks.rememberColor(hex)}
          />
        ))}
      </div>
      {marks.error && <p role="alert">{marks.error}</p>}
    </details>
  );
}

function curlHint(eInk: boolean, reduceMotion: boolean, writingMode: string) {
  if (eInk) return '墨水屏模式下使用无动画翻页。';
  if (reduceMotion) return '已开启减少动态效果，当前使用无动画翻页。';
  if (writingMode.startsWith('vertical')) return '竖排阅读时使用平移翻页。';
  if (
    typeof document.startViewTransition !== 'function' ||
    !globalThis.CSS?.supports?.('view-transition-name', 'foliate-fold')
  )
    return '当前浏览器不支持仿真，已改用平移翻页。';
  return '仿真适用于横排分页。竖排或浏览器无法显示折页时，自动改用平移。';
}

export function EpubStylePanel() {
  const style = useEpubStyle();
  return <StyleControls style={style} />;
}

export function StyleControls({
  style,
  onClose,
  fontLoadStatus = 'ready',
  onRetryFont,
}: {
  style: ReturnType<typeof useEpubStyle>;
  onClose?: () => void;
  fontLoadStatus?: 'ready' | 'loading' | 'error';
  onRetryFont?: () => void;
}) {
  const { cfg, change, fontOptions, fontError, images, error, loaded, reloadPreferences } = style;
  const { tokens, prefs, reduceMotion } = useAnxTheme();
  const client = useQueryClient();
  const [message, setMessage] = useState('');
  const themes = useQuery({ queryKey: ['themes'], queryFn: api.listThemes });
  const { manual = cfg, backgroundEdit, appearance } = style;
  const following = !!cfg.followReadingAppearance;
  const night = manual.autoAdjustReadingTheme ? tokens.isDark : manual.selectedMode === 'night';
  const paper = cfg.customPaperColor || tokens.paper;
  const ink = cfg.customInkColor || tokens.ink;
  const image = following || manual.bgimgEnabled === false ? '' : manual.bgimg;
  const legacyNight = papers.find((p) => manual.bgimg === 'assets:paper_' + p.id + '_night.jpg');
  const pairLabel = manual.nightImage && (night
    ? '夜间 ' + manual.nightImage + ' · 日间 ' + manual.bgimg
    : '日间 ' + manual.bgimg + ' · 夜间 ' + manual.nightImage);
  const hasManualPaper = !!manual.customPaperColor ||
    (!manual.paper && manual.autoAdjustReadingTheme) ||
    (manual.paper === 'app' && !manual.autoAdjustReadingTheme && !!manual.selectedMode);
  const automaticPair = following || !manual.paper || manual.autoAdjustReadingTheme || !manual.selectedMode;
  const pairNight = automaticPair ? tokens.isDark : night;
  const selectPaper = (patch: Parameters<typeof change>[0]) => {
    backgroundEdit.current++;
    change(patch);
  };
  const choosePaper = (colors: Parameters<typeof change>[0]) =>
    selectPaper({ ...colors, followReadingAppearance: false, bgimgEnabled: false });
  const restoreImage = () => selectPaper({
    followReadingAppearance: false,
    ...(manual.bgimgEnabled === false && { bgimgEnabled: true }),
  });
  const chooseImage = (bgimg: string) => {
    if (!bgimg) {
      // Removing an appearance texture explicitly turns this into a fixed color.
      choosePaper(following
        ? { paper: undefined, autoAdjustReadingTheme: false, customPaperColor: paper, customInkColor: ink }
        : {});
      return;
    }
    const pair = papers.find((p) => bgimg === 'assets:paper_' + p.id + '.jpg');
    // Choosing a named texture again must also select its own ink. The
    // dedicated restore action keeps any older custom color combination.
    if (!pair && bgimg === manual.bgimg) return restoreImage();
    selectPaper({
      followReadingAppearance: false,
      bgimg,
      bgimgEnabled: true,
      nightImage: pair ? bgimg.replace('.jpg', '_night.jpg') : undefined,
      ...(pair ? {
        paper: pair.id, autoAdjustReadingTheme: automaticPair,
        customPaperColor: pairNight ? pair.paperNight : pair.paperDay,
        customInkColor: pairNight ? pair.inkNight : pair.inkDay,
      } : following ? {
        paper: undefined, autoAdjustReadingTheme: false, customPaperColor: paper, customInkColor: ink,
      } : {}),
    });
  };
  const updateTheme = async (key?: string) => {
    setMessage('');
    try {
      if (key) await requestJson('/api/themes/' + encodeURIComponent(key), { method: 'DELETE' });
      else
        await requestJson('/api/themes', {
          method: 'POST',
          body: JSON.stringify({
            backgroundColor: nativeColor(paper),
            textColor: nativeColor(ink),
            backgroundImagePath: '',
          }),
        });
      await client.invalidateQueries({ queryKey: ['themes'] });
    } catch (e) {
      setMessage((e as Error).message);
    }
  };
  const upload = (kind: 'font' | 'bgimg') => (
    <label
      className={action + ' flex cursor-pointer items-center justify-center'}
      title={kind === 'font' ? '上传字体' : '上传背景'}
    >
      <Upload size={16} />
      <input
        aria-label={kind === 'font' ? '上传字体' : '上传背景'}
        className="sr-only"
        type="file"
        accept={kind === 'font' ? fontFormats : '.jpg,.jpeg,.png,.webp'}
        onChange={async (e) => {
          const file = e.target.files?.[0];
          e.target.value = '';
          if (!file) return;
          const selection = kind === 'bgimg' ? ++backgroundEdit.current : undefined;
          setMessage('');
          try {
            const { name } = await api.uploadAsset(kind, file);
            await client.invalidateQueries({ queryKey: ['assets', kind] });
            if (kind === 'font') change({ fontName: name, fontPath: name });
            // A slow upload must not undo a subsequent paper or image choice.
            else if (selection === backgroundEdit.current) chooseImage(name);
          } catch (e) {
            setMessage((e as Error).message);
          }
        }}
      />
    </label>
  );
  const slider = ([key, label, min, max, step, unit]: (typeof scales)[number]) => (
    <label className="block" key={key}>
      <span className="flex items-center justify-between">
        {label}
        <small className="tabular-nums opacity-70">
          {cfg[key]}
          {unit}
        </small>
      </span>
      <input
        aria-label={label}
        type="range"
        className="w-full cursor-pointer accent-[var(--anx-primary)]"
        min={min}
        max={max}
        step={step}
        value={cfg[key]}
        onChange={(e) => change({ [key]: Number(e.target.value) })}
      />
    </label>
  );
  const select = (
    key:
      | 'writingMode'
      | 'textAlign'
      | 'maxColumnCount'
      | 'bgimgFit'
      | 'codeHighlightTheme'
      | 'convertChineseMode',
    label: string,
    options: Record<string, string>,
  ) => (
    <label className="flex items-center gap-2">
      <span className="shrink-0">{label}</span>
      <select
        aria-label={label}
        className={field}
        value={cfg[key]}
        onChange={(e) =>
          change({ [key]: key === 'maxColumnCount' ? Number(e.target.value) : e.target.value })
        }
      >
        {Object.entries(options).map(([v, n]) => (
          <option key={v} value={v}>
            {n}
          </option>
        ))}
      </select>
    </label>
  );

  return (
    <div className={onClose ? 'flex h-full flex-col' : ''}>
      {onClose && (
        <div className="flex items-center justify-between border-b border-[var(--anx-outline-variant)] px-4 py-3">
          <strong>排版与阅读主题</strong>
          <button aria-label="关闭排版" onClick={onClose}>
            <X size={18} />
          </button>
        </div>
      )}
      <div className={onClose ? 'min-h-0 flex-1 overflow-y-auto p-4' : 'py-2'}>
        <PreferenceConflicts group="reading" fields={style.conflicts} />
        {(error || message) && (
          <p className="mb-2 text-sm" role="alert">
            {message || error}{' '}
            {error && (
              <button className={action} onClick={() => void reloadPreferences()}>
                重新读取
              </button>
            )}
          </p>
        )}
        {!crypto.subtle && <p>请使用 HTTPS 或本机地址匹配云端字体和背景。</p>}
        <fieldset disabled={!loaded} className="min-w-0 space-y-3 text-sm disabled:opacity-60">
          <button
            type="button"
            aria-label="跟随外观"
            aria-pressed={following}
            className="flex w-full items-center justify-between rounded-xl border px-3 py-2 text-left"
            style={{
              color: tokens.ink,
              backgroundColor: tokens.paper,
              borderColor: following ? tokens.primary : tokens.outlineVariant,
            }}
            onClick={() => selectPaper({ followReadingAppearance: true })}
          >
            <span>跟随外观<small className="ml-2 opacity-80">{appearance?.label}</small></span>
            {following && <Check size={17} aria-hidden />}
          </button>
          <div className="grid grid-cols-5 gap-1">
            {PAPER_PRESETS.map((p) => {
              const selected = !following && !image && !cfg.paper &&
                cfg.customPaperColor?.toUpperCase() === p.bg && cfg.customInkColor?.toUpperCase() === p.fg;
              return (
                <button
                  key={p.id}
                  className="min-h-10 rounded-xl border text-xs"
                  aria-pressed={selected}
                  style={{
                    color: p.fg,
                    background: p.bg,
                    borderColor: selected ? tokens.primary : tokens.outlineVariant,
                    boxShadow: selected ? 'inset 0 0 0 1px ' + tokens.primary : undefined,
                  }}
                  onClick={() => choosePaper({
                    paper: undefined,
                    autoAdjustReadingTheme: false,
                    customPaperColor: p.bg,
                    customInkColor: p.fg,
                  })}
                >
                  {p.label}
                </button>
              );
            })}
          </div>
          <div className="flex gap-2">
            <select
              aria-label="纸张背景"
              className={field}
              value={following ? 'appearance' : image}
              onChange={(e) => chooseImage(e.target.value)}
            >
              {following && <option value="appearance" disabled>手选背景图</option>}
              <option value="">无背景图</option>
              {legacyNight && <option value={manual.bgimg}>{legacyNight.label} · 夜间纸纹</option>}
              {papers.map((p) => (
                <option key={p.id} value={'assets:paper_' + p.id + '.jpg'}>
                  {p.label} · 日夜纸纹
                </option>
              ))}
              {[1, 2, 3, 4, 5, 6].map((i) => (
                <option key={i} value={'assets:bg' + i + '.jpg'}>
                  内置背景 {i}
                </option>
              ))}
              {images.data?.items.map((f) => (
                <option key={f.name} value={f.name}>
                  {f.name === manual.bgimg && pairLabel ? pairLabel : f.name}
                </option>
              ))}
            </select>
            {upload('bgimg')}
          </div>
          {following && hasManualPaper && (!manual.bgimg || manual.bgimgEnabled === false) && (
            <button type="button" className={action + ' mr-2'}
              onClick={() => selectPaper({ followReadingAppearance: false })}>
              恢复手选纸张
            </button>
          )}
          {!image && manual.bgimg && (
            <button type="button" className={action} onClick={restoreImage}>
              恢复上次背景
            </button>
          )}
          {images.isError && <p>读取背景图失败。</p>}
          {!following && (manual.paper || (image && manual.nightImage)) && (
            <label className="flex items-center gap-2">
              <span className="shrink-0">日夜用纸</span>
              <select
                aria-label="日夜用纸"
                className={field}
                value={manual.autoAdjustReadingTheme ? 'auto' : manual.selectedMode ?? 'day'}
                onChange={(e) => selectPaper(e.target.value === 'auto' ? { autoAdjustReadingTheme: true } : {
                  ...(manual.autoAdjustReadingTheme && { autoAdjustReadingTheme: false }),
                  selectedMode: e.target.value === 'night' ? 'night' : 'day',
                })}
              >
                <option value="auto">随外观明暗切换</option>
                <option value="day">固定日间</option>
                <option value="night">固定夜间</option>
              </select>
            </label>
          )}
          {style.unknownPair && (
            <p className="text-xs opacity-70">
              无法确认自定义配色的日夜顺序，保留原色。选择跟随外观或下方的日夜纸张可自动换色。
            </p>
          )}
          {prefs.eInk && <p>墨水屏模式使用黑字白底，保留原来的颜色与背景。</p>}
          <div className="grid grid-cols-4 gap-1">
            {(['slide', 'scroll', 'noAnimation', 'curl'] as const).map((mode, i) => (
              <button
                key={mode}
                className="min-h-10 rounded-xl text-[13px]"
                style={{ background: cfg.pageTurnStyle === mode ? tokens.primaryContainer : tokens.surface }}
                aria-pressed={cfg.pageTurnStyle === mode}
                onClick={() => change({ pageTurnStyle: mode })}
              >
                {['平移', '滚动', '无动画', '仿真'][i]}
              </button>
            ))}
          </div>
          {cfg.pageTurnStyle === 'curl' && (
            <p className="text-sm opacity-80" role="status">
              {curlHint(prefs.eInk, reduceMotion, cfg.writingMode)}
            </p>
          )}
          <div className="flex gap-2">
            <select
              aria-label="阅读字体"
              value={cfg.fontName}
              className={field}
              onChange={(e) => {
                const name = e.target.value;
                change({ fontName: name, fontPath: name === 'system' || name === 'book' ? '' : name });
              }}
            >
              <option value="system">跟随系统字体</option>
              <option value="book">书籍原带字体</option>
              {fontOptions.map((f) => (
                <option key={f.name} value={f.name}>
                  {f.label}
                </option>
              ))}
            </select>
            {upload('font')}
          </div>
          {fontLoadStatus === 'loading' && <p role="status">正在加载字体，正文暂用上次成功的字体。</p>}
          {fontLoadStatus === 'error' && (
            <div role="alert" className="flex items-center gap-2 text-sm">
              <span>字体加载失败，正文继续使用上次成功的字体。</span>
              <button type="button" className={action} onClick={onRetryFont}>重试</button>
            </div>
          )}
          {fontError && (
            <p role="alert">
              字体列表读取失败。
              <button type="button" className={action} onClick={style.reloadFonts}>重试</button>
            </p>
          )}
          <label className="flex items-center gap-2">
            <input
              type="checkbox"
              checked={cfg.useBookStyles}
              onChange={(e) => change({ useBookStyles: e.target.checked })}
            />
            保留书籍原有排版
          </label>
          {!cfg.useBookStyles && scales.slice(0, 3).map(slider)}
          <details className="space-y-3">
            <summary className="cursor-pointer py-2 font-medium">文字、边距与分栏</summary>
            {!cfg.useBookStyles && scales.slice(3, 7).map(slider)}
            {scales.slice(7, 10).map(slider)}
            {select('maxColumnCount', '分栏', { 0: '自动', 1: '单栏', 2: '双栏' })}
            {cfg.maxColumnCount === 0 && slider(scales[10])}
            {select('writingMode', '文字方向', {
              auto: '跟随书籍',
              'horizontal-tb': '横排',
              'vertical-rl': '竖排 · 从右到左',
              'vertical-lr': '竖排 · 从左到右',
            })}
            {select('textAlign', '对齐', {
              auto: '跟随书籍',
              justify: '两端对齐',
              left: '左对齐',
              center: '居中',
              right: '右对齐',
            })}
            {select('convertChineseMode', '简繁转换', { none: '原文', s2t: '简体转繁体', t2s: '繁体转简体' })}
            {select(
              'codeHighlightTheme',
              '代码高亮',
              Object.fromEntries(codeThemes.map((t) => [t, t === 'off' ? '关闭' : t])),
            )}
          </details>
          <ReadingInfoSettings cfg={cfg} change={change} />
          <MarkDefaults />
          <details className="space-y-3">
            <summary className="cursor-pointer py-2 font-medium">自定义主题与背景</summary>
            <div className="grid grid-cols-3 gap-2">
              {papers.map((p) => {
                const bg = pairNight ? p.paperNight : p.paperDay,
                  fg = pairNight ? p.inkNight : p.inkDay;
                const selected = !following && !image && cfg.paper === p.id;
                return (
                  <button
                    key={p.id}
                    className="rounded-xl py-2"
                    style={{ background: bg, color: fg, boxShadow: selected ? 'inset 0 0 0 2px ' + tokens.primary : undefined }}
                    aria-pressed={selected}
                    onClick={() => choosePaper({
                      paper: p.id,
                      autoAdjustReadingTheme: automaticPair,
                      customPaperColor: bg, customInkColor: fg,
                    })}
                  >
                    {p.label}
                  </button>
                );
              })}
            </div>
            <div className="flex flex-wrap items-center justify-between gap-1">
              <label>
                纸色{' '}
                <input
                  aria-label="纸色"
                  type="color"
                  value={paper}
                  onChange={(e) =>
                    choosePaper({
                      paper: undefined,
                      autoAdjustReadingTheme: false,
                      customPaperColor: e.target.value,
                      customInkColor: ink,
                    })
                  }
                />
              </label>
              <label>
                墨色{' '}
                <input
                  aria-label="墨色"
                  type="color"
                  value={ink}
                  onChange={(e) =>
                    choosePaper({
                      paper: undefined,
                      autoAdjustReadingTheme: false,
                      customInkColor: e.target.value,
                      customPaperColor: paper,
                    })
                  }
                />
              </label>
              <button className={action} onClick={() => void updateTheme()}>
                保存配色
              </button>
            </div>
            {themes.data?.themes
              .filter((t) => !t.isDeleted)
              .map((t) => {
                const bg = webColor(t.backgroundColor),
                  fg = webColor(t.textColor);
                if (!bg || !fg) return null;
                return (
                  <div className="flex items-center gap-2" key={t.themeKey}>
                    <button
                      className="flex-1 rounded-xl p-2"
                      style={{ color: fg, background: bg }}
                      onClick={() =>
                        choosePaper({
                          paper: undefined,
                          autoAdjustReadingTheme: false,
                          customPaperColor: bg,
                          customInkColor: fg,
                        })
                      }
                    >
                      云端配色 · {bg}
                    </button>
                    <button
                      aria-label={'删除配色 ' + bg}
                      onClick={() => {
                        if (confirm('从云库删除这组配色？')) void updateTheme(t.themeKey);
                      }}
                    >
                      <X size={16} />
                    </button>
                  </div>
                );
              })}
            {image && (
              <>
                {scales.slice(11).map(slider)}
                {select('bgimgFit', '适应方式', { cover: '裁切铺满', stretch: '拉伸' })}
              </>
            )}
          </details>
          <details className="space-y-3">
            <summary className="cursor-pointer py-2 font-medium">自定义 CSS</summary>
            <textarea
              aria-label="自定义 CSS"
              className={field + ' font-mono'}
              rows={6}
              placeholder="p { color: #333 !important; }"
              value={cfg.customCSS}
              onChange={(e) => change({ customCSS: e.target.value })}
            />
            {!safeCss(cfg.customCSS) && (
              <p role="alert">无法启用或同步含外部资源、转义、注释和 @ 规则的样式。</p>
            )}
            <label className="flex items-center gap-2">
              <input
                type="checkbox"
                disabled={!safeCss(cfg.customCSS)}
                checked={cfg.customCSSEnabled && safeCss(cfg.customCSS)}
                onChange={(e) => change({ customCSSEnabled: e.target.checked })}
              />
              在此云库启用自定义 CSS
            </label>
          </details>
          <button
            className={action}
            onClick={() => {
              if (!confirm('恢复默认排版与纸色？已保存的配色和自定义 CSS 会保留。')) return;
              const {
                readingInfo,
                pageTurnMode,
                pageTurningType,
                customPageTurnConfig,
                swapPageTurnArea,
                customCSS,
                bgimg, bgimgBlur, bgimgOpacity, bgimgFit, customPaperColor, customInkColor,
                autoAdjustReadingTheme,
                bionicReading,
                ...typography
              } = DEFAULT_READER_STYLE;
              selectPaper({ ...typography, followReadingAppearance: true });
            }}
          >
            恢复默认排版
          </button>
        </fieldset>
      </div>
    </div>
  );
}

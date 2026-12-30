import { useEffect, useState } from 'react';
import { type RelocatedPayload } from './foliateBridge';
import {
  type InfoChoice,
  type ReadingInfo,
  type InfoRow,
  infoLabels,
  tapActions,
  tapMap,
  tapPresets,
} from './readingPreferences';
import type { ReaderStyleConfig } from './readerStyle';

const sides = ['left', 'center', 'right'] as const;
const sections = ['header', 'footer'] as const;
type Battery = EventTarget & { level: number };

function ClockAndBattery({ clock, power }: { clock: boolean; power: boolean }) {
  const [time, setTime] = useState(new Date());
  const [level, setLevel] = useState<number>();
  useEffect(() => {
    if (!clock) return;
    let timer: number;
    const update = () => {
      setTime(new Date());
      timer = window.setTimeout(update, 60000 - (Date.now() % 60000));
    };
    update();
    return () => clearTimeout(timer);
  }, [clock]);
  useEffect(() => {
    if (!power) return;
    let live = true;
    let battery: Battery | undefined;
    const update = () => {
      if (battery && battery.level >= 0 && battery.level <= 1) setLevel(Math.round(battery.level * 100));
    };
    void (navigator as Navigator & { getBattery?: () => Promise<Battery> })
      .getBattery?.()
      .then((b) => {
        if (!live) return;
        battery = b;
        update();
        b.addEventListener('levelchange', update);
      })
      .catch(() => {});
    return () => {
      live = false;
      battery?.removeEventListener('levelchange', update);
    };
  }, [power]);
  return (
    <>
      {power && level != null && (
        <span aria-label={'电量 ' + level + '%'} className="mr-1 rounded-sm border px-1">
          {level}%
        </span>
      )}
      {clock && (
        <time>
          {String(time.getHours()).padStart(2, '0')}:{String(time.getMinutes()).padStart(2, '0')}
        </time>
      )}
    </>
  );
}

export function ReadingInfoBars({
  info,
  location,
  title,
}: {
  info: ReadingInfo;
  location?: RelocatedPayload | null;
  title: string;
}) {
  if (!location || (!location.chapterCurrentPage && !location.percentage)) return null;
  const item = (kind: InfoChoice) => {
    switch (kind) {
      case 'chapterTitle':
        return location.chapterCurrentPage === 1 ? title : location.chapterTitle;
      case 'chapterProgress':
        return location.chapterTotalPages
          ? location.chapterCurrentPage + '/' + location.chapterTotalPages
          : null;
      case 'bookProgress':
        return (100 * location.percentage).toFixed(2) + '%';
      case 'none':
        return null;
      default:
        return <ClockAndBattery clock={kind !== 'battery'} power={kind !== 'time'} />;
    }
  };
  return sections.map((name) => {
    const row = info[name];
    if (sides.every((k) => row[k] === 'none')) return null;
    return (
      <div
        key={name}
        data-reading-info={name}
        className="pointer-events-none absolute flex select-none justify-between gap-1 leading-tight tabular-nums opacity-70"
        style={{
          [name === 'header' ? 'top' : 'bottom']: row.verticalMargin,
          left: row.leftMargin,
          right: row.rightMargin,
          fontSize: row.fontSize,
        }}
      >
        {sides.map((k) => (
          <span key={k} className="min-w-0 flex-1 truncate" style={{ textAlign: k }}>
            {item(row[k])}
          </span>
        ))}
      </div>
    );
  });
}

export function ReadingInfoSettings({
  cfg,
  change,
}: {
  cfg: ReaderStyleConfig;
  change: (patch: Partial<ReaderStyleConfig>) => void;
}) {
  const custom = cfg.pageTurnMode === 'custom';
  const actions = tapMap(cfg);
  return (
    <>
      <details className="space-y-3">
        <summary className="cursor-pointer py-2 font-medium">点击翻页区域</summary>
        <p className="text-sm">
          {!custom && !cfg.pageTurningType && '预设 1 可用鼠标点击左右页边留白翻页，点击中间开关工具栏。'}
          鼠标点到文字不会翻页。
        </p>
        <select
          aria-label="点击翻页区域"
          className="rounded-lg border p-2"
          value={custom ? 'custom' : cfg.pageTurningType}
          onChange={(e) =>
            change(
              e.target.value === 'custom'
                ? { pageTurnMode: 'custom' }
                : { pageTurnMode: 'simple', pageTurningType: Number(e.target.value) },
            )
          }
        >
          {tapPresets.map((_, i) => (
            <option key={i} value={i}>
              预设 {i + 1}
            </option>
          ))}
          <option value="custom">自定义</option>
        </select>
        {!custom && (
          <label className="ml-3">
            <input
              type="checkbox"
              checked={cfg.swapPageTurnArea}
              onChange={(e) => change({ swapPageTurnArea: e.target.checked })}
            />{' '}
            交换前后页
          </label>
        )}
        <div className="grid grid-cols-3 gap-1 text-center text-xs">
          {actions.map((action, i) =>
            custom ? (
              <select
                key={i}
                aria-label={'点击区域 ' + (i + 1)}
                className="min-w-0 rounded-lg border py-3"
                value={action}
                onChange={(e) => {
                  const next = [...actions];
                  next[i] = Number(e.target.value);
                  change({ customPageTurnConfig: next.join(',') });
                }}
              >
                {tapActions.map((text, n) => (
                  <option key={n} value={n}>
                    {text}
                  </option>
                ))}
              </select>
            ) : (
              <span className="rounded-lg bg-[var(--anx-surface)] py-3" key={i}>
                {tapActions[action]}
              </span>
            ),
          )}
        </div>
        {!actions.includes(3) && <p>当前未设置菜单区域，阅读时可用右上角按钮显示工具栏。</p>}
      </details>
      <details className="space-y-3">
        <summary className="cursor-pointer py-2 font-medium">页眉与页脚</summary>
        {sections.map((name) => {
          const label = name === 'header' ? '页眉' : '页脚';
          const row = cfg.readingInfo[name];
          const update = (patch: Partial<InfoRow>) =>
            change({ readingInfo: { ...cfg.readingInfo, [name]: { ...row, ...patch } } });
          return (
            <fieldset key={name} className="min-w-0 space-y-2">
              <legend>{label}</legend>
              <div className="grid grid-cols-3 gap-1 text-xs">
                {sides.map((key, i) => (
                  <select
                    className="min-w-0 rounded-lg border py-2"
                    key={key}
                    aria-label={label + ['左侧', '中间', '右侧'][i]}
                    value={row[key]}
                    onChange={(e) => update({ [key]: e.target.value })}
                  >
                    {Object.entries(infoLabels).map(([v, n]) => (
                      <option key={v} value={v}>
                        {n}
                      </option>
                    ))}
                  </select>
                ))}
              </div>
              {(
                [
                  ['fontSize', '字号'],
                  ['verticalMargin', '垂直边距'],
                  ['leftMargin', '左边距'],
                  ['rightMargin', '右边距'],
                ] as const
              ).map(([key, text]) => (
                <label key={key} className="flex items-center gap-3 text-xs">
                  {text}
                  <input
                    aria-label={label + text}
                    className="min-w-0 flex-1"
                    type="range"
                    min={key === 'fontSize' ? 8 : 0}
                    max={key === 'fontSize' ? 24 : 80}
                    value={row[key]}
                    onChange={(e) => update({ [key]: Number(e.target.value) })}
                  />
                  <span className="w-8">{row[key]}px</span>
                </label>
              ))}
            </fieldset>
          );
        })}
        <p className="text-xs opacity-70">浏览器不提供电量时会略过电量显示。</p>
      </details>
    </>
  );
}

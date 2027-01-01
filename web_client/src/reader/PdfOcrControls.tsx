import { useEffect, useState } from 'react';
import { Link, useLocation } from 'react-router-dom';
import { useNativeHost } from '../nativeHost';
import { sceneOff, useSceneEnabled } from '../api/scenePermissions';
import { parsePages, formatPages, type OcrBatch } from './pdfOcrBatch';
import { engineOptions, isRemote } from './pdfOcrEngines';
import { OcrRegionPicker, QuickExtract, pageImage } from './PdfOcrRegion';
import type { PdfRegionAnchor } from './locators';

export type PdfPageRangeMode = 'page' | 'range' | 'all';

export function PdfPageRange({
  page,
  total,
  mode,
  setMode,
  value,
  setValue,
  disabled,
  label = '识别范围',
}: {
  page: number;
  total: number;
  mode: PdfPageRangeMode;
  setMode: (mode: PdfPageRangeMode) => void;
  value: string;
  setValue: (value: string) => void;
  disabled: boolean;
  label?: string;
}) {
  return (
    <div className="min-w-0 space-y-2">
      <label className="block text-sm">
        {label}
        <select
          aria-label={label}
          className="mt-1 w-full min-h-10 rounded border p-2"
          value={mode}
          disabled={disabled}
          onChange={(event) => setMode(event.target.value as PdfPageRangeMode)}
        >
          <option value="page">本页 · {page}</option>
          <option value="range">指定页码</option>
          <option value="all">全书</option>
        </select>
      </label>
      {mode === 'range' && (
        <label className="block text-sm">
          指定页码
          <input
            aria-label="指定页码"
            className="mt-1 w-full min-w-0 min-h-10 rounded border p-2"
            placeholder="例如 1,3–5,12"
            disabled={disabled}
            value={value}
            onChange={(event) => setValue(event.target.value)}
          />
        </label>
      )}
      <p className="text-xs opacity-80">按 PDF 实际页码处理。可输入 1,3–5,12。</p>
    </div>
  );
}

// ReaderRoutes keeps the current PDF, range and progress mounted beneath
// this settings dialog. A browser can still keep the two tabs side by side.
function ReaderSettingsLink({ to, label }: { to: string; label: string }) {
  const source = useLocation();
  return (
    <Link
      className="underline"
      to={to}
      state={{ chatReturn: source.key, settingsChild: true, parentTitle: '阅读' }}
    >
      {label}
    </Link>
  );
}

function OcrSettingsLink({ rapid = false }: { rapid?: boolean }) {
  const to = '/settings?section=ocr' + (rapid ? '#rapidocr' : '');
  const label = '去配置';
  return useNativeHost() ? (
    <ReaderSettingsLink to={to} label={label} />
  ) : (
    <a className="underline" target="_blank" rel="noopener noreferrer" href={to}>
      {label}
    </a>
  );
}

export function PdfOcrControls({
  batch,
  page,
  total,
  bookKey,
  sha,
  saved,
  machine,
  busy,
  setBusy,
  allowCopy,
  jump,
  askAi,
}: {
  batch: OcrBatch;
  page: number;
  total: number;
  bookKey: string;
  sha?: string | null;
  saved: boolean;
  machine: boolean;
  busy: boolean;
  setBusy: (busy: boolean) => void;
  allowCopy: boolean;
  jump: (page: number) => void;
  askAi?: (text: string, area: PdfRegionAnchor) => void;
}) {
  const [mode, setMode] = useState<PdfPageRangeMode>('page');
  const [range, setRange] = useState(String(page));
  const [area, setArea] = useState<PdfRegionAnchor>();
  const [opened, setOpened] = useState(false);
  const { progress, pending, checkEngines } = batch;
  // A separate settings window can be used side by side without changing
  // document visibility. Share any refetch already started on tab return.
  useEffect(() => {
    const refresh = () => {
      void checkEngines({ cancelRefetch: false });
    };
    window.addEventListener('focus', refresh);
    return () => window.removeEventListener('focus', refresh);
  }, [checkEngines]);
  const pages =
    mode === 'page'
      ? [page]
      : mode === 'all'
        ? Array.from({ length: total }, (_, i) => i + 1)
        : parsePages(range, total);
  const selected = pending?.engine ?? batch.name;
  const engine = batch.engines.find((candidate) => candidate.name === selected);
  const unavailable = !batch.engines.some((candidate) => candidate.name === selected);
  const aiEnabled = useSceneEnabled('ocr');
  const chatEnabled = useSceneEnabled('chat');
  const url = pageImage(bookKey, page, sha);
  const selectedPages = new Set(pages);
  const protectedPages = (batch.protectedPages ?? []).filter((protectedPage) =>
    selectedPages.has(protectedPage),
  );
  const confirmedPages = (batch.confirmedPages ?? []).filter((p) => selectedPages.has(p));
  const confirmed = new Set(confirmedPages);
  const blanks = (batch.pages ?? [])
    .filter((row) => row.empty && !row.partial && selectedPages.has(row.page) && !confirmed.has(row.page))
    .map((row) => row.page);
  const hasPending = !!pending;
  const oldRegionJob = !!pending?.area;
  const isBatch = mode !== 'page';
  const canStart =
    !busy &&
    !progress &&
    !hasPending &&
    pages.length > 0 &&
    !!engine &&
    !((saved || protectedPages.length) && mode === 'page');

  return (
    <section className="min-w-0 space-y-3" aria-label="识别范围和方式">
      {batch.checking ? (
        <p role="status">正在检查识别服务…</p>
      ) : batch.serviceError ? (
        <p role="alert">
          {batch.serviceError}{' '}
          <button
            type="button"
            className="min-h-10 underline"
            disabled={busy || !!progress}
            onClick={() => void checkEngines()}
          >
            重试
          </button>
        </p>
      ) : (
        unavailable &&
        (aiEnabled || selected !== 'vision') && (
          <p role="status">
            {selected === 'rapid' ? 'RapidOCR 尚未就绪。' : '原识别方式暂不可用。'}
            已有识别结果和校正仍可查看。 <OcrSettingsLink rapid={selected === 'rapid'} />
          </p>
        )
      )}
      {!aiEnabled && <p role="status">{sceneOff('ocr')}</p>}

      <label className="block text-sm">
        识别服务
        <select
          aria-label="识别服务"
          className="mt-1 w-full min-h-10 rounded border p-2"
          value={selected}
          disabled={busy || !!progress || hasPending}
          onChange={(event) => batch.setName(event.target.value)}
        >
          {engineOptions(batch.engines, selected, batch.checking).map((candidate) => (
            <option key={candidate.name} value={candidate.name} disabled={candidate.disabled}>
              {candidate.label}
            </option>
          ))}
        </select>
      </label>
      <p className="text-xs opacity-80">
        {isRemote(selected)
          ? '确认后才会发送图像给所选服务，可能产生费用。'
          : '由云库服务器处理，图像不会发往外部识别服务。'}
      </p>

      <PdfPageRange
        page={page}
        total={total}
        mode={mode}
        setMode={setMode}
        value={range}
        setValue={setRange}
        disabled={busy || !!progress || hasPending}
      />
      {mode === 'range' && !pages.length && <p role="alert">请输入 1 至 {total} 之间的页码，例如 1,3–5。</p>}
      {protectedPages.length > 0 && (
        <p role="status">
          本次范围内有 {protectedPages.length} 页已有校正、草稿或待处理建议，将跳过第{' '}
          {formatPages(protectedPages)} 页。
        </p>
      )}
      {saved && mode === 'page' && page === pages[0] && (
        <p className="text-xs">本页已有校正。如需重新识别，请先撤销本页校正。</p>
      )}
      {confirmedPages.length > 0 && (
        <p className="text-xs">
          {isBatch
            ? '批量识别会跳过已人工确认的第 ' + formatPages(confirmedPages) + ' 页。'
            : '本页已人工确认，可在「对照校正」中撤销确认。'}
        </p>
      )}

      {blanks.length > 0 && (
        <p className="text-xs">
          第 {formatPages(blanks)}{' '}
          页未识别出文字，待对照原页。批量识别会跳过这些页，可单独重识别或在「对照校正」中确认无正文。
          {blanks[0] !== page && (
            <button type="button" className="min-h-10 underline" onClick={() => jump(blanks[0])}>
              查看第 {blanks[0]} 页
            </button>
          )}
        </p>
      )}
      {progress ? (
        <button type="button" className="min-h-10 rounded border px-3 py-2" onClick={batch.stop}>
          {batch.queued ? '取消排队' : '暂停'} · {progress}
        </button>
      ) : pending ? (
        <div className="space-y-2 rounded border p-3">
          <p>
            待继续 ·{' '}
            {batch.engines.find((candidate) => candidate.name === pending.engine)?.label ?? '请检查识别配置'}{' '}
            · 第 {formatPages(pending.pages)} 页{pending.area ? '（旧版框选任务）' : ''}
          </p>
          <p className="text-sm">
            剩余 {pending.pages.length} / {pending.total} 页。已完成结果会保留。
          </p>
          {oldRegionJob ? (
            <p>旧版框选任务不能继续，请放弃剩余任务后重新选择区域。</p>
          ) : (
            <button
              type="button"
              className="min-h-10 rounded border px-3 py-2"
              disabled={busy || unavailable}
              onClick={() => void batch.resume()}
            >
              {pending.failed ? '重试失败页' : '继续识别'}
            </button>
          )}
          <button
            type="button"
            className="min-h-10 rounded border px-3 py-2"
            disabled={busy}
            onClick={() => {
              if (window.confirm('放弃剩余任务？已完成的识别结果将保留。')) void batch.discard();
            }}
          >
            放弃剩余任务
          </button>
          {!pending.pages.includes(page) && (
            <button type="button" className="min-h-10 underline" onClick={() => jump(pending.pages[0])}>
              查看第 {pending.pages[0]} 页
            </button>
          )}
        </div>
      ) : (
        <button
          type="button"
          className="min-h-10 rounded border px-3 py-2"
          disabled={!canStart}
          onClick={() => void batch.run(pages, isBatch)}
        >
          {mode === 'page'
            ? machine
              ? '重新识别本页'
              : '识别本页'
            : mode === 'range'
              ? '识别指定页码'
              : '识别全书'}
        </button>
      )}

      <details
        className="space-y-2 rounded-xl border p-3"
        onToggle={(e) => {
          if (e.currentTarget.open) setOpened(true);
        }}
      >
        <summary className="cursor-pointer font-medium min-h-9">框选提取 · 第 {page} 页</summary>
        <div className="flex flex-wrap items-center justify-between gap-2">
          <div>
            <p className="text-xs opacity-80">
              独立临时操作，不加入批量任务，不写入识别结果或校正，也不进入索引。
            </p>
          </div>
          {area && (
            <button
              type="button"
              className="min-h-10 underline"
              disabled={busy}
              onClick={() => setArea(undefined)}
            >
              清空框选
            </button>
          )}
        </div>
        {opened && (
          <OcrRegionPicker
            url={url}
            page={page}
            area={area}
            onChange={setArea}
            disabled={busy || !!progress}
          />
        )}
        {area && engine && (
          <QuickExtract
            key={JSON.stringify([area, engine.name, engine.scope])}
            area={area}
            url={url}
            bookKey={bookKey}
            sha={sha}
            engine={engine}
            allowCopy={allowCopy}
            aiEnabled={chatEnabled}
            askAi={askAi}
            busy={busy || !!progress}
            setBusy={setBusy}
            refresh={batch.refresh}
          />
        )}
        {area && !engine && <p role="alert">当前识别服务不可用，无法提取所选区域。</p>}
      </details>

      {!progress && (
        <div className="flex flex-wrap gap-3 text-sm">
          {machine && (
            <button
              type="button"
              className="min-h-10 underline"
              disabled={busy || hasPending}
              onClick={() => void batch.clear(page)}
            >
              清除本页机器识别结果
            </button>
          )}
          <button
            type="button"
            className="min-h-10 underline"
            disabled={busy || hasPending}
            onClick={() => void batch.clear()}
          >
            清除全书机器识别结果
          </button>
        </div>
      )}
      <p className="text-xs opacity-75">清除只移除机器结果。校正、草稿和批注都会保留。</p>
      {batch.readError && (
        <p role="alert">
          {batch.readError}{' '}
          <button
            type="button"
            className="min-h-10 underline"
            disabled={busy || !!progress || batch.checking}
            onClick={() => void batch.refresh()}
          >
            重试读取
          </button>
        </p>
      )}
      {batch.status && <p role="status">{batch.status}</p>}
    </section>
  );
}

import { useState } from 'react';
import { Link, useLocation } from 'react-router-dom';
import { useNativeHost } from '../nativeHost';
import { sceneOff, useSceneEnabled } from '../api/scenePermissions';
import { parsePages, formatPages, type OcrBatch } from './pdfOcrBatch';
import { engineOptions, isRemote } from './pdfOcrEngines';
import { OcrRegionPicker, QuickExtract, pageImage } from './PdfOcrRegion';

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
  const label = rapid ? '安装或检查 RapidOCR' : '文字识别设置';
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
}) {
  const [range, setRange] = useState(String(page));
  const [selecting, setSelecting] = useState(!!batch.area);
  const { progress, pending, area } = batch;
  const crop = selecting || !!area;
  const pages = crop ? (area ? [page] : []) : parsePages(range, total);
  const engine = batch.engines.find((e) => e.name === batch.name);
  const vision = batch.engines.find((e) => e.name === 'vision');
  const current = pages.length === 1 && pages[0] === page;
  const url = pageImage(bookKey, page, sha);
  const selected = pending?.engine ?? batch.name;
  const unavailable = !batch.engines.some((e) => e.name === selected);
  const aiEnabled = useSceneEnabled('ocr');
  return (
    <section className="space-y-2" aria-label="识别范围和方式">
      <div className="flex flex-wrap gap-3">
        <OcrSettingsLink />
        <button
          className="underline"
          disabled={busy || !!progress || batch.checking}
          onClick={() => void batch.refresh()}
        >
          {batch.checking ? '正在检查…' : '刷新服务'}
        </button>
      </div>
      {batch.unavailable && <p role="alert">无法读取部分识别服务，请检查设置或刷新服务。</p>}
      {!aiEnabled && <p role="status">{sceneOff('ocr')}</p>}
      {!batch.checking && unavailable && selected === 'rapid' && (
        <p role="status">
          RapidOCR 尚未就绪。已有识别结果和校正仍可查看。
          <OcrSettingsLink rapid />
        </p>
      )}
      {!batch.checking && unavailable && selected !== 'rapid' && (aiEnabled || selected !== 'vision') && (
        <p role="alert">原识别方式暂不可用，请在文字识别设置中检查模型和服务。</p>
      )}
      {progress ? (
        <button className="rounded border p-2" onClick={batch.stop}>
          暂停 · {progress}
        </button>
      ) : pending ? (
        <div className="space-y-2">
          <p>
            待继续 · {batch.engines.find((e) => e.name === pending.engine)?.label ?? '请检查识别配置'} · 第{' '}
            {formatPages(pending.pages)} 页{pending.area ? '（框选区域）' : ''}
          </p>
          <p>
            剩余 {pending.pages.length} / {pending.total} 页
          </p>
          <button
            className="rounded border p-2"
            disabled={busy || unavailable}
            onClick={() => void batch.resume()}
          >
            {pending.failed ? '重试失败页' : '继续识别'}
          </button>
          <button
            className="ml-3 underline"
            disabled={busy}
            onClick={() => {
              if (window.confirm('放弃剩余任务？已完成的识别结果将保留。')) {
                void batch.discard();
                setSelecting(false);
              }
            }}
          >
            放弃剩余任务
          </button>
          {pending.pages[0] !== page && (
            <button className="underline" onClick={() => jump(pending.pages[0])}>
              查看第 {pending.pages[0]} 页
            </button>
          )}
        </div>
      ) : (
        <div className="space-y-2">
          <select
            aria-label="识别服务"
            className="w-full border rounded p-2"
            value={batch.name}
            disabled={busy}
            onChange={(e) => batch.setName(e.target.value)}
          >
            {engineOptions(batch.engines, batch.name, batch.checking).map((e) => (
              <option key={e.name} value={e.name} disabled={e.disabled}>
                {e.label}
              </option>
            ))}
          </select>
          <p className="text-xs opacity-80">
            {isRemote(batch.name)
              ? '仅在你确认后发送所选页面或区域图像，可能产生费用。'
              : '在云库服务器处理，图像不会发往外部识别服务。'}
          </p>
          <div className="flex flex-wrap gap-2 items-center">
            <button
              className="rounded border p-2"
              disabled={busy}
              aria-pressed={!crop && current}
              onClick={() => {
                setRange(String(page));
                setSelecting(false);
                batch.setArea(undefined);
              }}
            >
              本页
            </button>
            <button
              className="rounded border p-2"
              disabled={busy}
              aria-pressed={!crop && pages.length === total}
              onClick={() => {
                setRange('1–' + total);
                setSelecting(false);
                batch.setArea(undefined);
              }}
            >
              全书
            </button>
            <button
              className="rounded border p-2"
              disabled={busy}
              aria-pressed={crop}
              onClick={() => {
                setSelecting(!crop);
                batch.setArea(undefined);
              }}
            >
              {crop ? '取消框选' : '框选区域'}
            </button>
          </div>
          {crop ? (
            <>
              <OcrRegionPicker url={url} page={page} area={area} onChange={batch.setArea} disabled={busy} />
              {vision && batch.name !== 'vision' && (
                <button className="underline" disabled={busy} onClick={() => batch.setName('vision')}>
                  用 AI 临时提取文字或公式
                </button>
              )}
              {aiEnabled && !vision && !batch.checking && (
                <p className="text-xs">
                  如需临时提取文字或公式，请先在文字识别设置中配置支持图像的 AI 模型。
                </p>
              )}
            </>
          ) : (
            <>
              <label className="flex items-center gap-2">
                页码范围
                <input
                  className="min-w-0 flex-1 rounded border p-2"
                  placeholder="1,3–5"
                  disabled={busy}
                  value={range}
                  onChange={(e) => setRange(e.target.value)}
                />
              </label>
              {!pages.length ? (
                <p role="alert">请输入 1 至 {total} 之间的页码，例如 1,3–5。</p>
              ) : (
                <p className="text-xs">已选 {pages.length} 页。批量识别跳过已校正和完整识别的页面。</p>
              )}
            </>
          )}
          {crop && batch.name === 'vision' ? (
            area &&
            vision && (
              <QuickExtract
                key={JSON.stringify([area, vision.scope])}
                area={area}
                url={url}
                bookKey={bookKey}
                sha={sha}
                engine={vision}
                allowCopy={allowCopy}
                busy={busy}
                setBusy={setBusy}
                refresh={batch.refresh}
              />
            )
          ) : (
            <>
              {saved && current && <p className="text-xs">本页已经校正。机器识别不会覆盖人工校正。</p>}
              <button
                className="rounded border px-3 py-2"
                disabled={busy || !pages.length || !engine || (saved && current)}
                onClick={() => {
                  void batch.run(pages).then(() => setSelecting(false));
                }}
              >
                {crop ? '识别框选区域' : current ? (machine ? '重新识别本页' : '识别本页') : '开始识别'}
              </button>
            </>
          )}
        </div>
      )}
      {!progress && (
        <div className="flex flex-wrap gap-3 text-xs">
          {machine && (
            <button className="underline" disabled={busy} onClick={() => void batch.clear(page)}>
              清除本页识别结果
            </button>
          )}
          <button className="underline" disabled={busy} onClick={() => void batch.clear()}>
            清除本书识别结果
          </button>
        </div>
      )}
    </section>
  );
}

import { useState } from 'react';
import { useQuery } from '@tanstack/react-query';
import { api, ApiError, requestJson } from '../api/client';
import type { ReadingDataItem } from '../api/types';
import { useReadingDraft } from '../api/useReadingDraft';
import type { OcrManifest } from './pdfOcrCache';
import type { OcrBatch } from './pdfOcrBatch';
import { PdfOcrControls } from './PdfOcrControls';
import { requestOcr } from './pdfOcrEngines';
import { OcrCrop, ProofDiff, lineCrop, pageImage } from './PdfOcrRegion';

type Box = [number, number, number, number];
type OcrLine = { text: string; box: Box; charBoxes?: Box[] };
export type OcrPage = { lines: OcrLine[]; partial?: boolean };
type Correction = ReadingDataItem<OcrPage> & { versions?: (OcrPage | null)[] };
type Corrections = { id: string; items: Correction[]; recognition?: OcrManifest };
import { ocrText } from './pdfSearch';
export { ocrText };

export function usePdfCorrections(bookKey: string, sha?: string | null) {
  return useQuery({
    queryKey: ['pdf-corrections', bookKey, sha],
    queryFn: ({ signal }) => requestJson<Corrections>(
      '/api/pdf/' + encodeURIComponent(bookKey) + '/corrections?sha=' + encodeURIComponent(sha ?? ''), { signal },
    ),
    retry: false,
    refetchOnMount: 'always',
    gcTime: 0,
  });
}

export function correctPage(text: string, source?: OcrPage): OcrPage {
  const values = text.replace(/\r\n?/g, '\n').split('\n');
  const sameCount = source?.lines.length === values.length;
  const lines = values.map((value, index): OcrLine => {
    const original = sameCount ? source?.lines[index] : undefined;
    if (original?.text === value) return original;
    // Never associate edited characters with stale glyph boxes. An empty
    // rectangle is the native representation of text without geometry.
    return { text: value, box: original?.box ?? [0, 0, 0, 0] };
  });
  return source?.partial ? { lines, partial: true } : { lines };
}

function readDraft(raw: string): { text: string; revision?: string } | null {
  if (!raw) return null;
  try {
    const value = JSON.parse(raw);
    if (typeof value?.text === 'string') return value;
  } catch {
    // An older draft may contain plain text and no revision.
  }
  return { text: raw, revision: 'unknown' };
}

interface Props {
  bookKey: string;
  page: number;
  total: number;
  id: string;
  saved?: Correction;
  machine?: OcrPage;
  original: string;
  refresh: () => Promise<unknown>;
  batch: OcrBatch;
  sha?: string | null;
  allowCopy: boolean;
  jump: (page: number) => void;
}

export function PdfOcr({
  bookKey,
  page,
  total,
  id,
  saved,
  machine,
  original,
  refresh,
  batch,
  sha,
  allowCopy,
  jump,
}: Props) {
  const key = id + '/' + page;
  const [draft, setDraft, clear] = useReadingDraft('pdf-ocr', bookKey, sha ?? '', key);
  const [message, setMessage] = useState('');
  const [busy, setBusy] = useState(false);
  const { progress } = batch;
  const source = saved?.data ?? machine;
  const persisted = readDraft(draft);
  const changed = persisted != null && persisted.revision !== saved?.revision;
  const text = persisted?.text ?? (saved || machine?.lines.length ? ocrText(source) : original);
  const [requestedLine, setLine] = useState(0);
  const line = Math.min(requestedLine, Math.max(0, (source?.lines.length ?? 1) - 1));
  const [proposal, setProposal] = useState<{ before: string; after: string; line: number }>();
  const row = source?.lines[line];
  const parts = text.split('\n');
  const vision = batch.engines.find((e) => e.name === 'vision');
  const located = !!row && row.box[2] > row.box[0] && row.box[3] > row.box[1];
  const edit = (value: string) => {
    setDraft(JSON.stringify({ text: value, revision: persisted ? persisted.revision : saved?.revision }));
    setProposal(undefined);
    setMessage('');
  };
  const changeLine = (index: number) => {
    setLine(index);
    setProposal(undefined);
    setMessage('');
  };
  const proofread = async () => {
    if (!vision || !located || !parts[line]?.trim()) return;
    if (
      !window.confirm(
        '将向 ' +
          vision.label +
          ' 发送第 ' +
          page +
          ' 页第 ' +
          (line + 1) +
          ' 行的图像和该行文字，可能产生费用。继续吗？',
      )
    )
      return;
    setBusy(true);
    setMessage('');
    setProposal(undefined);
    try {
      const answer = await requestOcr<OcrPage>(bookKey, page, {
        engine: 'vision',
        scope: vision.scope,
        sha,
        area: lineCrop(row.box),
        proofread: parts[line],
      });
      const after = answer.lines[0]?.text;
      if (!after || after === parts[line]) setMessage('未发现需要改动的文字。');
      else setProposal({ before: text, after, line });
    } catch (error) {
      setMessage(error instanceof ApiError ? error.message : '未取得校对建议，请检查 OCR 模型和页面。');
      void batch.refresh();
    } finally {
      setBusy(false);
    }
  };
  const write = async (remove = false) => {
    if (busy || changed) return;
    if (
      saved?.hasConflict &&
      !window.confirm(remove ? '确认舍弃本页所有校正版本并删除？' : '确认以编辑框中的内容合并本页所有版本？')
    )
      return;
    if (remove && !saved?.hasConflict && !window.confirm('删除本页人工校正？其他设备同步后也会移除。'))
      return;
    setBusy(true);
    setMessage('');
    try {
      const chosen = saved?.versions?.find((v) => v && ocrText(v) === text) ?? source;
      if (saved?.hasConflict)
        await requestJson('/api/pdf/' + encodeURIComponent(bookKey) + '/resolve/' + page, {
          method: 'POST',
          body: JSON.stringify({ sha, revision: saved.revision, delete: remove, data: correctPage(text, chosen) }),
        });
      else if (remove) await api.deleteReadingData('corrections', key, saved?.revision);
      else await api.upsertReadingData('corrections', key, correctPage(text, source), saved?.revision);
      clear();
      await refresh();
      setMessage(remove ? '已删除校正' : '校正已保存');
    } catch (e) {
      setMessage(e instanceof Error ? e.message : '操作未完成，请联网后重试。');
      await refresh();
    } finally {
      setBusy(false);
    }
  };
  return (
    <div
      className="space-y-3 text-sm"
      onCopy={(e) => {
        if (!allowCopy) e.preventDefault();
      }}
      onCut={(e) => {
        if (!allowCopy) e.preventDefault();
      }}
    >
      <strong>
        第 {page} 页 · {saved ? '已校正' : machine ? '识别结果' : original ? '原生文本' : '扫描页'}
        {source?.partial ? '（局部）' : ''}
      </strong>
      <p className="text-xs opacity-75">
        识别结果和人工校正分别保存在云库。整页校正优先用于搜索、朗读和重排。框选内容可单独搜索。
      </p>
      {source?.partial && <p className="text-xs">局部识别只补充框选区域，不会代替整页朗读或重排。</p>}
      {!saved && machine?.lines.length === 0 && (
        <p className="text-xs">本页未识别出文字。批量识别会跳过此页，可单独重试。</p>
      )}
      <PdfOcrControls
        {...{ batch, page, total, bookKey, sha, allowCopy, busy, setBusy, jump }}
        saved={!!saved}
        machine={!!machine}
      />
      {batch.status && <p role="status">{batch.status}</p>}
      {allowCopy && text.trim() && (
        <button
          className="underline"
          onClick={async () => {
            try {
              await navigator.clipboard.writeText(text);
              setMessage('已复制本页文字。');
            } catch {
              setMessage('复制失败，请从编辑框选择文字后复制。');
            }
          }}
        >
          复制本页文字
        </button>
      )}
      {!allowCopy && <p>此 PDF 不允许复制文字。</p>}
      {saved?.hasConflict && (
        <section className="space-y-2">
          <p role="alert">本页有多个版本，可选用任一版本再编辑合并。</p>
          {saved.versions?.map((version, i) => (
            <div key={i} className="border rounded p-2">
              <pre className="whitespace-pre-wrap break-words max-h-36 overflow-auto">
                {version ? ocrText(version) : '已删除'}
              </pre>
              {version && (
                <button
                  className="underline"
                  onClick={() =>
                    setDraft(JSON.stringify({ text: ocrText(version), revision: saved.revision }))
                  }
                >
                  选用版本 {i + 1}
                </button>
              )}
            </div>
          ))}
        </section>
      )}
      <textarea
        aria-label="PDF 校正文字"
        value={text}
        rows={10}
        disabled={busy}
        onChange={(e) => edit(e.target.value)}
        className="block rounded-xl border p-3 w-full leading-relaxed"
        placeholder="识别本页或手动录入文字"
      />
      {row && parts.length !== source?.lines.length && (
        <p className="text-xs">行数已改变，暂时无法对照原图。保存后这些文字不再关联原有行框。</p>
      )}
      {row && parts.length === source?.lines.length && !saved?.hasConflict && !changed && (
        <section className="rounded-lg border p-3 space-y-2" aria-label="逐行校正">
          <div className="flex flex-wrap items-center gap-2">
            <label>
              校对第{' '}
              <input
                type="number"
                min={1}
                max={parts.length}
                value={line + 1}
                disabled={busy}
                className="w-16 border rounded p-1"
                onChange={(e) => {
                  const i = e.target.valueAsNumber - 1;
                  if (Number.isInteger(i) && i >= 0 && i < parts.length) changeLine(i);
                }}
              />{' '}
              行
            </label>
            <button disabled={busy || line === 0} className="underline" onClick={() => changeLine(line - 1)}>
              上一行
            </button>
            <button
              disabled={busy || line + 1 === parts.length}
              className="underline"
              onClick={() => changeLine(line + 1)}
            >
              下一行
            </button>
          </div>
          {located ? (
            <>
              <OcrCrop
                url={pageImage(bookKey, page, sha)}
                box={lineCrop(row.box)}
                alt={'第 ' + (line + 1) + ' 行原图'}
              />
              <p className="text-xs">
                {row.charBoxes?.length === Array.from(parts[line]).length && row.text === parts[line]
                  ? '已有字符位置，可在原页逐字选择。'
                  : '字符位置将根据行框估算。'}
              </p>
            </>
          ) : (
            <p className="text-xs">本行没有原图坐标，可手动修改。</p>
          )}
          <label className="block">
            本行文字
            <input
              className="w-full rounded border p-2"
              disabled={busy}
              value={parts[line]}
              onChange={(e) => {
                const next = [...parts];
                next[line] = e.target.value;
                edit(next.join('\n'));
              }}
            />
          </label>
          {located &&
            (vision ? (
              <button
                className="underline"
                onClick={() => void proofread()}
                disabled={busy || !!progress || !parts[line].trim() || parts[line].length > 8192}
              >
                AI 校对本行
              </button>
            ) : (
              <p className="text-xs">如需 AI 校对，请在文字识别设置中选择支持图像的模型。</p>
            ))}
          {proposal && proposal.before === text && proposal.line === line && (
            <div className="rounded border p-2 space-y-2">
              <ProofDiff before={parts[line]} after={proposal.after} />
              <button
                className="underline"
                onClick={() => {
                  const next = [...parts];
                  next[line] = proposal.after;
                  edit(next.join('\n'));
                }}
              >
                采用到草稿
              </button>
              <button className="ml-3" onClick={() => setProposal(undefined)}>
                忽略
              </button>
            </div>
          )}
        </section>
      )}
      {changed && <p role="alert">本页已有其他修改，请核对当前版本和草稿。</p>}
      {changed && <pre className="whitespace-pre-wrap">当前版本 · {ocrText(saved?.data) || '已删除'}</pre>}
      {changed && (
        <button
          className="underline"
          onClick={() => setDraft(JSON.stringify({ text, revision: saved?.revision }))}
        >
          已核对，继续编辑草稿
        </button>
      )}
      {draft && (
        <button
          className="underline"
          onClick={() => {
            if (window.confirm('放弃本页草稿并重新读取？')) clear();
          }}
        >
          放弃本页草稿
        </button>
      )}
      <div className="flex flex-wrap gap-3">
        <button
          className="rounded-xl px-3 py-2"
          style={{ background: 'var(--anx-primary)', color: 'var(--anx-on-primary)' }}
          disabled={busy || changed || !text.trim()}
          onClick={() => void write()}
        >
          {saved?.hasConflict ? '合并校正' : '保存校正'}
        </button>
        {saved && (
          <button disabled={busy || changed} onClick={() => void write(true)}>
            删除校正
          </button>
        )}
      </div>
      {message && <p role="status">{message}</p>}
    </div>
  );
}

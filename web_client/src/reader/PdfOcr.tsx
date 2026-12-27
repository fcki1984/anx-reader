import { useState } from 'react';
import { useQuery } from '@tanstack/react-query';
import { api, requestJson } from '../api/client';
import type { ReadingDataItem } from '../api/types';
import { useReadingDraft } from '../api/useReadingDraft';
import { parsePages, formatPages, type OcrBatch } from './pdfOcrBatch';
export { mergeArea } from './pdfOcrBatch';

type Box = [number, number, number, number];
type OcrLine = { text: string; box: Box; charBoxes?: Box[] };
export type OcrPage = { lines: OcrLine[]; partial?: boolean };
type Correction = ReadingDataItem<OcrPage> & { versions?: (OcrPage | null)[] };
type Corrections = { id: string; items: Correction[] };
export const ocrText = (page?: OcrPage) => page?.lines.map((line) => line.text).join('\n') ?? '';

export function usePdfCorrections(bookKey: string) {
  return useQuery({
    queryKey: ['pdf-corrections', bookKey],
    queryFn: () => requestJson<Corrections>(`/api/pdf/${encodeURIComponent(bookKey)}/corrections`),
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
}

export function PdfOcr({ bookKey, page, total, id, saved, machine, original, refresh, batch }: Props) {
  const key = id + '/' + page;
  const [draft, setDraft, clear] = useReadingDraft('pdf-ocr', bookKey, key);
  const [message, setMessage] = useState('');
  const [busy, setBusy] = useState(false);
  const [range, setRange] = useState(String(page));
  const pages = batch.area ? [page] : parsePages(range, total);
  const { progress, pending } = batch;
  const source = saved?.data ?? machine;
  const persisted = readDraft(draft);
  const changed = persisted != null && persisted.revision !== saved?.revision;
  const text = persisted?.text ?? (source ? ocrText(source) : original);
  const [line, setLine] = useState(0);
  const [proposal, setProposal] = useState<{ before: string; after: string; line: number }>();
  const row = source?.lines[line];
  const parts = text.split('\n');
  const vision = batch.engines.find((e) => e.name === 'vision');
  const proofread = async () => {
    if (!vision || !row || !parts[line]?.trim()) return;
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
      const answer = await requestJson<OcrPage>('/api/pdf/' + encodeURIComponent(bookKey) + '/ocr/' + page, {
        method: 'POST',
        body: JSON.stringify({
          engine: 'vision',
          scope: vision.scope,
          area: row.box,
          proofread: parts[line],
        }),
      });
      const after = answer.lines[0]?.text;
      if (!after || after === parts[line]) setMessage('未发现需要改动的文字。');
      else setProposal({ before: text, after, line });
    } catch {
      setMessage('未取得校对建议，请检查 OCR 模型和页面。');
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
          body: JSON.stringify({ revision: saved.revision, delete: remove, data: correctPage(text, chosen) }),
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
    <div className="space-y-3 text-sm">
      <strong>
        第 {page} 页 · {saved ? '已校正' : machine ? '识别结果' : original ? '原生文本' : '扫描页'}
        {source?.partial ? '（局部）' : ''}
      </strong>
      <p className="text-xs opacity-70">识别结果缓存在本浏览器，保存校正后同步。批量识别跳过已校正页。</p>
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
          <button className="rounded border p-2" onClick={() => void batch.resume()}>
            继续识别
          </button>
          <button className="ml-3 underline" onClick={batch.discard}>
            放弃剩余任务
          </button>
        </div>
      ) : (
        <div className="flex flex-wrap gap-2 items-center">
          <select
            aria-label="识别服务"
            className="w-full border rounded p-1"
            value={batch.name}
            onChange={(e) => batch.setName(e.target.value)}
          >
            {batch.engines.map((e) => (
              <option key={e.name} value={e.name}>
                {e.label}
              </option>
            ))}
          </select>
          {batch.area ? (
            <button className="underline" onClick={() => batch.setArea(undefined)}>
              已框选 · 取消框选
            </button>
          ) : (
            <>
              <label>
                页码{' '}
                <input
                  className="w-24 rounded border p-1"
                  placeholder="1,3–5"
                  value={range}
                  onChange={(e) => setRange(e.target.value)}
                />
              </label>
              <button className="underline" onClick={() => setRange('1–' + total)}>
                全书
              </button>
            </>
          )}
          <button
            className="rounded border p-2"
            disabled={busy || !pages.length || (!!saved && pages.length === 1 && pages[0] === page)}
            onClick={() => void batch.run(pages)}
          >
            {batch.area ? '识别框选区域' : pages.length === 1 && pages[0] === page ? '识别本页' : '开始识别'}
          </button>
          {machine && (
            <button className="underline" onClick={() => void batch.clear(page)}>
              清除本页识别结果
            </button>
          )}
        </div>
      )}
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
        onChange={(e) => {
          setDraft(
            JSON.stringify({
              text: e.target.value,
              revision: persisted ? persisted.revision : saved?.revision,
            }),
          );
          setMessage('');
        }}
        className="block rounded-xl border p-3 w-full leading-relaxed"
        placeholder="识别本页或手动录入文字"
      />
      {vision && row && parts.length === source?.lines.length && !saved?.hasConflict && !changed && (
        <div className="space-y-2">
          <label>
            校对第{' '}
            <input
              type="number"
              min={1}
              max={parts.length}
              value={line + 1}
              className="w-16 border rounded p-1"
              onChange={(e) => {
                const i = Number(e.target.value) - 1;
                if (Number.isInteger(i) && i >= 0 && i < parts.length) setLine(i);
                setProposal(undefined);
              }}
            />{' '}
            行
          </label>
          <button
            className="ml-3 underline"
            onClick={() => void proofread()}
            disabled={
              busy ||
              !!progress ||
              !parts[line].trim() ||
              row.box[2] <= row.box[0] ||
              row.box[3] <= row.box[1]
            }
          >
            AI 校对本行
          </button>
          {proposal && proposal.before === text && (
            <div className="rounded border p-2 space-y-2">
              <p>原文 · {parts[proposal.line]}</p>
              <p>建议 · {proposal.after}</p>
              <button
                className="underline"
                onClick={() => {
                  const updated = [...parts];
                  updated[proposal.line] = proposal.after;
                  setDraft(JSON.stringify({ text: updated.join('\n'), revision: saved?.revision }));
                  setProposal(undefined);
                }}
              >
                采用到草稿
              </button>
              <button className="ml-3" onClick={() => setProposal(undefined)}>
                忽略
              </button>
            </div>
          )}
        </div>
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

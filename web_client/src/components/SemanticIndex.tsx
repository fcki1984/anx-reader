import { useState } from 'react';
import { useQuery, useQueryClient, useMutation } from '@tanstack/react-query';
import { api, ApiError } from '../api/client';
import type { SemanticAction, SemanticModelStatus } from '../api/types';

const button =
  'rounded-full border px-3 py-2 text-xs disabled:opacity-45 aria-pressed:bg-[var(--anx-primary-container)]';

const modelMiB = (model: SemanticModelStatus) =>
  ((model.modelBytes + model.tokenizerBytes) / 1048576).toFixed(2);
const vectorMiB = (model: SemanticModelStatus, count: number) =>
  ((count * model.dimensions * Float32Array.BYTES_PER_ELEMENT) / 1048576).toFixed(2);

export function useSemanticIndex(bookKey?: string) {
  const query = useQuery({
    queryKey: ['searchStatus', 'semanticIndex', bookKey ?? ''],
    queryFn: () => api.semanticStatus(bookKey),
    retry: false,
    staleTime: 0,
    refetchInterval: (q) =>
      q.state.data?.running || q.state.data?.models?.some((m) => m.downloading) ? 900 : false,
  });
  const status = query.data;
  const model = status?.models?.find((m) => m.key === status.selected);
  return {
    query,
    status,
    model,
    ready: !query.isError && model?.available && model.readyBooks > 0 ? model : undefined,
  };
}

export function SemanticIndex({ keywordBusy = false }: { keywordBusy?: boolean }) {
  const { query, status, model } = useSemanticIndex();
  const client = useQueryClient();
  const change = useMutation({
    mutationFn: ({ action, key, batchSize }: { action: SemanticAction; key: string; batchSize?: number }) =>
      api.changeSemantic(action, key, undefined, { batchSize }),
    onSuccess: (data) => client.setQueryData(['searchStatus', 'semanticIndex', ''], data),
    onSettled: () => {
      for (const key of ['searchStatus', 'globalSearch', 'servicesConfig'])
        void client.invalidateQueries({ queryKey: [key] });
    },
  });
  if (query.isError || !status?.models)
    return query.isFetching ? (
      <p>正在核对本机模型…</p>
    ) : (
      <button type="button" className={button} onClick={() => void query.refetch()}>
        无法读取语义索引，点击重试
      </button>
    );
  const busy = keywordBusy || change.isPending || status.running || status.models.some((m) => m.downloading);
  const act = (action: SemanticAction, key = status.selected) => {
    const model = status.models.find((m) => m.key === key);
    const target = model?.title;
    if (
      action === 'download' &&
      model &&
      !window.confirm(
        `由云库服务器从 huggingface.co 的 Xenova 仓库下载 ${target}（版本 ${model.key.split('-').at(-1)}，合计 ${modelMiB(model)} MiB）？下载不会发送书籍和阅读记录，校验完成后需自行选用。`,
      )
    )
      return;
    if (
      action === 'remove' &&
      !window.confirm(
        `移除当前云库安装的 ${target} 文件？已建的语义索引会保留。移除当前模型后，全库将切回关键词。`,
      )
    )
      return;
    if (
      (action === 'rebuild' || action === 'clear') &&
      !window.confirm(
        `${action === 'clear' ? '清除' : '重新建立'}当前云库的 ${target} 语义索引？原书、笔记和客户端索引不变。`,
      )
    )
      return;
    change.mutate({ action, key });
  };
  return (
    <section aria-label="语义索引管理" className="space-y-2 break-words text-sm">
      <strong>本地嵌入模型</strong>
      <p className="text-xs opacity-80">
        当前云库共用这个选择。服务器本地处理 EPUB、PDF、MOBI、AZW3、FB2（含 ZIP）、TXT 和 Markdown。 EPUB
        以外的书会先准备关键词索引。下载模型需单独确认，检索不请求外部服务。
      </p>
      {!status.runtime && <p role="alert">服务器未配置本地编码程序，当前仅可用关键词。</p>}
      <button
        type="button"
        className={button}
        disabled={busy}
        aria-pressed={status.selected === 'off'}
        onClick={() => act('select', 'off')}
      >
        仅关键词
      </button>
      {status.models.map((m) => (
        <div key={m.key} className="space-y-1 rounded-xl bg-[var(--anx-surface)] p-2.5">
          <div className="flex flex-wrap items-center justify-between gap-1">
            <button
              type="button"
              className={button}
              disabled={!m.available || busy}
              aria-pressed={m.key === status.selected}
              onClick={() => act('select', m.key)}
            >
              {m.title}
            </button>
            <span className="text-xs">
              {m.dimensions} 维 ·{' '}
              {m.source === 'mounted'
                ? '服务器已安装'
                : m.source === 'imported'
                  ? '本库已安装并校验'
                  : '未安装或校验失败'}
            </span>
          </div>
          <p className="text-xs">
            {m.id === 'bge' && '适合用中文提问，查找中文书中的相关段落。'}
            {m.id === 'e5' && '适合多语言和跨语言检索，例如用中文查英文原著。'}
          </p>
          <p className="text-xs">
            模型和分词器 {modelMiB(m)} MiB · 每万段向量约 {vectorMiB(m, 10000)} MiB
          </p>
          <p className="text-xs">
            {m.key === status.selected ? '已选 · ' : ''}版本 {m.key.split('-').at(-1)}
            {m.key === status.selected && m.total > 0 && ` · 已编码 ${m.done}/${m.total} 段`}
          </p>
          {m.source === 'missing' && !m.imported && status.runtime && (
            <>
              <button
                type="button"
                className={button}
                disabled={m.downloading ? change.isPending : busy}
                onClick={() => act(m.downloading ? 'pauseDownload' : 'download', m.key)}
              >
                {m.downloading ? '暂停下载' : m.downloaded ? '继续下载' : '从 Hugging Face 下载'}
              </button>
              {(m.downloading || !!m.downloaded) && (
                <span className="ml-1 text-xs">
                  {((m.downloaded ?? 0) / 1048576).toFixed(2)} / {modelMiB(m)} MiB
                </span>
              )}
              {!m.downloading && !!m.downloaded && (
                <button
                  type="button"
                  className="ml-1 text-xs underline"
                  disabled={busy}
                  onClick={() => act('clearDownload', m.key)}
                >
                  清除下载缓存
                </button>
              )}
              {m.downloadError && <p role="alert">{m.downloadError}</p>}
              <ImportModel model={m} disabled={busy} />
            </>
          )}
          {m.imported && (
            <button
              type="button"
              className="mr-3 text-xs underline disabled:opacity-45"
              disabled={busy}
              onClick={() => act('remove', m.key)}
            >
              移除本库安装的文件
            </button>
          )}
          {m.stored > 0 && (
            <button
              type="button"
              className="text-xs underline disabled:opacity-45"
              disabled={busy}
              onClick={() => act('clear', m.key)}
            >
              清除本库索引（{vectorMiB(m, m.stored)} MiB 向量）
            </button>
          )}
        </div>
      ))}
      <p className="text-xs opacity-80">向量大小不含正文、位置和数据库开销。</p>
      {status.models.some((m) => !m.available) && (
        <details className="text-xs">
          <summary className="cursor-pointer">如何安装模型</summary>
          选中同一版本的 model.onnx 和 tokenizer.json，确认后只会传给当前云库。管理员也可放入只读模型卷的 bge
          或 e5 目录，刷新后选择。
          <button type="button" className="p-2 underline" onClick={() => void query.refetch()}>
            重新检查
          </button>
        </details>
      )}
      {model?.available && (
        <label className="flex items-center gap-2 text-xs">
          每批编码段数
          <select
            className="rounded border px-2 py-1"
            value={status.batchSize ?? 4}
            disabled={busy}
            onChange={(e) =>
              change.mutate({ action: 'batch', key: model.key, batchSize: Number(e.target.value) })
            }
          >
            {[2, 4, 8, 16].map((n) => (
              <option key={n}>{n}</option>
            ))}
          </select>
          适用于本库，内存有限时可调小。
        </label>
      )}
      {status.paused && !status.running && (
        <p role="status">语义索引已暂停，定时任务也会跳过。手动继续建立语义索引后恢复。</p>
      )}
      {status.running ? (
        <div role="status" className="space-y-1">
          <p>
            {status.paused ? '正在暂停' : '正在建立'} · {status.current}
          </p>
          <button
            type="button"
            className={button}
            disabled={status.paused || change.isPending}
            onClick={() => act('pause')}
          >
            暂停建索引
          </button>
        </div>
      ) : model?.available && model.stored > 0 ? (
        <button type="button" className={button} disabled={busy} onClick={() => act('rebuild')}>
          重建语义索引
        </button>
      ) : null}
      {!status.books && <p>未找到支持语义索引的书籍。</p>}
      {status.error && <p role="alert">{status.error}</p>}
      {change.isError && (
        <p role="alert">
          {change.error instanceof ApiError ? change.error.message : '操作未完成，请刷新重试。'}
        </p>
      )}
    </section>
  );
}

function ImportModel({ model, disabled }: { model: SemanticModelStatus; disabled: boolean }) {
  const [picked, setPicked] = useState<File[]>([]);
  const weights = picked.find((f) => f.size === model.modelBytes && /\.onnx$/i.test(f.name));
  const tokenizer = picked.find((f) => f.size === model.tokenizerBytes && /\.json$/i.test(f.name));
  const valid = picked.length === 2 && weights && tokenizer;
  const client = useQueryClient();
  const upload = useMutation({
    mutationFn: () => api.importSemanticModel(model.key, weights!, tokenizer!),
    onSuccess: () => client.invalidateQueries({ queryKey: ['searchStatus', 'semanticIndex'] }),
  });
  return (
    <details className="text-xs">
      <summary className="cursor-pointer py-2 underline">导入本地模型文件</summary>
      <p>
        同时选择已下载的 ONNX 和 tokenizer.json 文件（共 {modelMiB(model)}{' '}
        MiB）。上传至当前云库后先校验版本，导入不会自动选用。
      </p>
      <input
        type="file"
        multiple
        accept=".onnx,.json"
        className="my-2 max-w-full"
        disabled={disabled || upload.isPending}
        aria-label={model.title + ' 模型和分词器'}
        onChange={(e) => {
          setPicked(Array.from(e.target.files ?? []));
          upload.reset();
        }}
      />
      {picked.length > 0 && !valid && <p role="alert">请选择这个版本对应的两份完整文件。</p>}
      <button
        type="button"
        className={button}
        disabled={disabled || upload.isPending || !valid}
        onClick={() => upload.mutate()}
      >
        {upload.isPending ? '正在上传并校验…' : '确认导入云库'}
      </button>
      {upload.isError && (
        <p role="alert">
          {upload.error instanceof ApiError ? upload.error.message : '上传失败，请检查连接和文件大小限制。'}
        </p>
      )}
    </details>
  );
}

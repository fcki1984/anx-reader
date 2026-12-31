import { useState, type ReactNode } from 'react';
import { useQuery, useQueryClient, useMutation } from '@tanstack/react-query';
import { api, ApiError } from '../api/client';
import type { SemanticAction, SemanticModelStatus, SearchHit } from '../api/types';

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

export function SemanticIndex({ bookKey }: { bookKey?: string }) {
  const { query, status, model } = useSemanticIndex(bookKey);
  const client = useQueryClient();
  const change = useMutation({
    mutationFn: ({
      action,
      key,
      batchSize,
      selection,
    }: {
      action: SemanticAction;
      key: string;
      batchSize?: number;
      selection?: Record<string, string>;
    }) => api.changeSemantic(action, key, bookKey, { batchSize, selection }),
    onSuccess: (data) => client.setQueryData(['searchStatus', 'semanticIndex', bookKey ?? ''], data),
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
  const busy = change.isPending || status.running || status.models.some((m) => m.downloading);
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
        `${action === 'clear' ? '清除' : '重新建立'}${bookKey ? '这本书' : '当前云库'}的 ${target} 语义索引？原书、笔记和客户端索引不变。`,
      )
    )
      return;
    change.mutate({ action, key });
  };
  return (
    <section aria-label="语义索引管理" className="space-y-2 break-words text-sm">
      <strong>本地嵌入模型</strong>
      <p className="text-xs opacity-80">
        当前云库共用这个选择。云端本地处理 EPUB 和 PDF。建立语义索引时会先准备所需的 PDF 文字索引。下载模型需单独确认，检索不请求外部服务。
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
            {m.key === status.selected ? '已选 · ' : ''}版本 {m.key.split('-').at(-1)} · {m.readyBooks}/
            {status.books} 本就绪
            {!!m.unindexedBooks && ` · ${m.unindexedBooks} 本未建`}
            {!!m.staleBooks && ` · ${m.staleBooks} 本已过期`}
            {!!m.partialBooks && ` · ${m.partialBooks} 本待继续`}
            {m.total > 0 && ` · ${m.done}/${m.total} 段`}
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
                  {((m.downloaded ?? 0) / 1048576).toFixed(2)} /{' '}
                  {modelMiB(m)} MiB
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
              清除{bookKey ? '本书' : '本库'}索引（{vectorMiB(m, m.stored)} MiB
              向量）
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
      ) : (
        model?.available && (
          <div className="flex flex-wrap gap-2">
            <button
              type="button"
              className={button}
              disabled={busy || !status.books || model.readyBooks === status.books}
              onClick={() => act('build')}
            >
              {model.readyBooks === status.books && status.books > 0
                ? '已建立'
                : model.done
                  ? '继续建立'
                  : '建立'}
              {bookKey ? '本书' : '全库'}语义索引
            </button>
            {model.done > 0 && (
              <button type="button" className={button} disabled={busy} onClick={() => act('rebuild')}>
                重建语义索引
              </button>
            )}
          </div>
        )
      )}
      {!bookKey && model?.available && status.books > 1 && (
        <SelectBooks
          key={model.key}
          busy={busy}
          build={(selection) => change.mutate({ action: 'build', key: model.key, selection })}
        />
      )}
      {!status.books && <p>未找到可用的 EPUB 或 PDF 原件。</p>}
      {status.failed > 0 && <p role="alert">{status.failed} 本未完成，请检查原件、文字层或校正版本。</p>}
      {status.error && <p role="alert">{status.error}</p>}
      {change.isError && (
        <p role="alert">
          {change.error instanceof ApiError ? change.error.message : '操作未完成，请刷新重试。'}
        </p>
      )}
    </section>
  );
}

export function ManageSemantic({ bookKey }: { bookKey?: string }) {
  const [open, setOpen] = useState(false);
  return (
    <>
      <button
        type="button"
        className="py-1 text-xs text-[var(--anx-primary)] underline"
        aria-expanded={open}
        onClick={() => setOpen(!open)}
      >
        {open ? '收起语义索引' : '管理语义索引'}
      </button>
      {open && (
        <div className="max-h-[38dvh] w-full overflow-auto overscroll-contain py-1">
          <SemanticIndex bookKey={bookKey} />
        </div>
      )}
    </>
  );
}

export function SemanticBookSearch({
  bookKey,
  sha,
  children,
  open,
}: {
  bookKey: string;
  sha?: string | null;
  children: ReactNode;
  open: (hit: SearchHit) => void;
}) {
  const { ready, model, status } = useSemanticIndex(bookKey);
  const [active, setActive] = useState('');
  const [preview, setPreview] = useState<SearchHit>();
  const [input, setInput] = useState('');
  const [term, setTerm] = useState('');
  const enabled = !!active && active === ready?.key;
  const results = useQuery({
    queryKey: ['globalSearch', 'semanticResults', bookKey, sha, active, term],
    queryFn: ({ signal }) =>
      api.searchLibrary({ scope: 'passages', bookKey, q: term, semanticModel: active, limit: 20 }, signal),
    enabled: enabled && !!term,
    retry: false,
    gcTime: 0,
  });
  if (status?.books === 0 && !active) return children;
  const matches = results.data?.hits.filter((h) => h.fileSha256 === sha && h.bookKey === bookKey);
  const current = matches?.find(
    (h) =>
      h.entityKey === preview?.entityKey && h.locator === preview.locator && h.preview === preview.preview,
  );
  return (
    <>
      <div className="flex flex-wrap items-center gap-2 px-2 py-1 text-xs">
        <button type="button" className={button} aria-pressed={!active} onClick={() => setActive('')}>
          关键词
        </button>
        <button
          type="button"
          className={button}
          aria-pressed={!!active}
          disabled={!ready}
          onClick={() => {
            setActive(ready!.key);
            setTerm('');
            setPreview(undefined);
          }}
        >
          语义
        </button>
        <ManageSemantic bookKey={bookKey} />
        <p className="w-full">
          {status?.running ? '正在建索引 · ' : ''}
          {ready?.title ??
            (model?.available ? '本书语义索引未完成，可在此建立。' : '请选择已安装的本地模型。')}
        </p>
      </div>
      {!active ? (
        children
      ) : !enabled ? (
        <p role="alert" className="p-2">
          模型或索引已变化，请重新选择或切回关键词。
        </p>
      ) : (
        <div className="min-h-0 flex-1 space-y-2 overflow-auto px-2 text-sm">
          <form
            className="flex gap-2"
            onSubmit={(e) => {
              e.preventDefault();
              setTerm(input.trim());
            }}
          >
            <input
              className="min-w-0 flex-1 rounded-xl border p-2"
              aria-label="书内语义问题"
              placeholder="用自己的话提问…"
              maxLength={256}
              value={input}
              onChange={(e) => {
                setInput(e.target.value);
                setTerm('');
                setPreview(undefined);
              }}
            />
            <button type="submit" className={button} disabled={!input.trim()}>
              搜索
            </button>
          </form>
          {term && results.isFetching && <p>正在查找相近段落…</p>}
          {results.isError ? (
            <p role="alert">语义检索不可用，请检查模型和本书索引，或切回关键词。</p>
          ) : (
            <>
              {matches?.length === 0 && <p>未找到当前版本的相近段落。</p>}
              {current ? (
                <article className="space-y-2 p-2">
                  <button type="button" className={button} onClick={() => setPreview(undefined)}>
                    返回结果
                  </button>
                  <p>{current.chapter}</p>
                  <blockquote className="whitespace-pre-wrap">{current.preview}</blockquote>
                  <button type="button" className={button} onClick={() => open(current)}>
                    从这里继续读
                  </button>
                </article>
              ) : (
                matches?.map((hit) => (
                  <button
                    type="button"
                    key={hit.entityKey}
                    className="block w-full rounded-lg border p-2 text-left"
                    onClick={() => setPreview(hit)}
                  >
                    <strong className="block text-xs">{hit.chapter}</strong>
                    {hit.preview}
                  </button>
                ))
              )}
            </>
          )}
        </div>
      )}
    </>
  );
}

export function SemanticTool({
  bookKey,
  value,
  change,
  compact,
}: {
  bookKey: string;
  value?: string;
  change: (model?: string) => void;
  compact?: boolean;
}) {
  const { ready } = useSemanticIndex(bookKey);
  return (
    <div>
      <label>
        <input
          type="checkbox"
          checked={!!value}
          disabled={!ready && !value}
          onChange={(e) => change(e.target.checked ? ready?.key : undefined)}
        />{' '}
        同时用云库本机模型检索{ready && ' · ' + ready.title}
      </label>
      {value && value !== ready?.key ? (
        <p role="alert">模型或版本已变化，请取消勾选并重新确认。</p>
      ) : (
        <small className="block">
          {ready ? '勾选后合并关键词和语义结果。' : '本书语义索引未就绪，目前仅查关键词。'}
        </small>
      )}
      {!compact && <ManageSemantic bookKey={bookKey} />}
    </div>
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
        同时选择已下载的 ONNX 和 tokenizer.json 文件（共{' '}
        {modelMiB(model)}{' '}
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

function SelectBooks({ busy, build }: { busy: boolean; build: (selection: Record<string, string>) => void }) {
  const [show, setShow] = useState(false);
  const [q, setQ] = useState('');
  const [picked, setPicked] = useState<Record<string, string>>({});
  const [limit, setLimit] = useState(60);
  const { data, isError, isFetching, refetch } = useQuery({
    queryKey: ['books', { showTrash: false }],
    queryFn: () => api.listBooks({ deleted: false }),
    enabled: show,
  });
  const books = (data?.books ?? []).filter(
    (b) => !b.isDeleted && b.hasFile && b.fileSha256 && ['epub', 'pdf'].includes(b.format.toLowerCase()),
  );
  const visible = books.filter((b) =>
    (b.title + ' ' + b.author).toLowerCase().includes(q.trim().toLowerCase()),
  );
  const chosen = Object.keys(picked).length;
  const stale = chosen !== books.filter((b) => picked[b.bookKey] === b.fileSha256).length;
  const all = visible.every((b) => picked[b.bookKey] === b.fileSha256);
  const pick = (items: typeof books, include: boolean) => {
    const update = { ...picked };
    for (const b of items) {
      if (include) update[b.bookKey] = b.fileSha256!;
      else delete update[b.bookKey];
    }
    setPicked(update);
  };
  return (
    <details onToggle={(e) => setShow(e.currentTarget.open)} className="text-sm">
      <summary className="cursor-pointer py-2 underline">选择部分书籍建索引</summary>
      {show && (
        <>
          <input
            type="search"
            aria-label="筛选待建索引书籍"
            className="w-full rounded-lg border p-2"
            placeholder="筛选书名或作者"
            value={q}
            onChange={(e) => {
              setQ(e.target.value);
              setLimit(60);
            }}
          />
          <div className="my-1 flex flex-wrap items-center gap-2 text-xs">
            <button
              type="button"
              disabled={busy || !visible.length}
              className={button}
              onClick={() => pick(visible, !all)}
            >
              {all ? '取消全选' : '全选'}（{visible.length}）
            </button>
            <button type="button" disabled={busy || !chosen} onClick={() => setPicked({})}>
              清空选择
            </button>
            <button
              type="button"
              className={button}
              disabled={busy || !chosen || stale || isError}
              onClick={() => {
                if (window.confirm(`为所选 ${chosen} 本书建立或续建语义索引？已完成的书将跳过。`))
                  build(picked);
              }}
            >
              建立所选索引（{chosen}）
            </button>
          </div>
          {(isError || stale) && (
            <button
              type="button"
              className="underline"
              onClick={() => {
                setPicked({});
                void refetch();
              }}
            >
              书目已变化或暂不可用，刷新重选
            </button>
          )}
          {isFetching && <p>正在读取书目…</p>}
          <div className="max-h-52 overflow-auto">
            {visible.slice(0, limit).map((b) => (
              <label key={b.bookKey} className="flex items-start gap-2 py-1">
                <input
                  type="checkbox"
                  className="mt-1"
                  checked={picked[b.bookKey] === b.fileSha256}
                  disabled={busy}
                  onChange={(e) => pick([b], e.target.checked)}
                />
                <span>
                  {b.title}
                  <small className="block opacity-70">
                    {b.author} · {b.format.toUpperCase()} · {b.fileSha256!.slice(0, 8)}
                  </small>
                </span>
              </label>
            ))}
            {visible.length > limit && (
              <button type="button" className={button} onClick={() => setLimit(limit + 60)}>
                显示更多
              </button>
            )}
          </div>
        </>
      )}
    </details>
  );
}

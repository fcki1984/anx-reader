import { useEffect, useRef, useState } from 'react';
import { useQueryClient } from '@tanstack/react-query';
import { api, ApiError, checkUploadSize, requestJson } from '../api/client';
import type { CloudBook } from '../api/types';
import { shelfPercent } from '../utils/shelf';
import { pill, primary, ShelfDialog, shelfError } from './ShelfDialogs';

type Preview =
  | { relation: 'same' | 'repair' }
  | { relation: 'duplicate'; otherTitle: string }
  | { relation: 'new'; token: string; compatible: boolean; annotationCount: number; noteCount: number };

function size(bytes?: number | null) {
  return bytes == null ? '大小未知' : bytes.toLocaleString() + ' 字节';
}

function format(name: string) {
  const lower = name.toLowerCase();
  if (lower.endsWith('.txt')) return 'TXT 转 EPUB';
  if (lower.endsWith('.fb2.zip')) return 'FB2.ZIP';
  return lower.split('.').pop()?.toUpperCase();
}

function cancel(path: string, token?: string) {
  if (token)
    void requestJson(path, { method: 'DELETE', body: JSON.stringify({ token }), keepalive: true }).catch(
      () => {
        // When the tab goes offline, the server also expires its preview.
      },
    );
}

export function BookEdition({
  book,
  close,
  done,
}: {
  book: CloudBook;
  close: () => void;
  done: (message: string) => void;
}) {
  const path = '/api/books/' + encodeURIComponent(book.bookKey) + '/edition';
  const client = useQueryClient();
  const token = useRef<string | undefined>(undefined);
  const [file, setFile] = useState<File>();
  const [preview, setPreview] = useState<Preview>();
  const [copyProgress, setProgress] = useState(false);
  const [copyNotes, setNotes] = useState(false);
  const [error, setError] = useState('');
  const [busy, setBusy] = useState(false);
  const active = useRef(false);
  const upload = useRef<AbortController | undefined>(undefined);

  useEffect(() => {
    active.current = true;
    return () => {
      active.current = false;
      upload.current?.abort();
      cancel(path, token.current);
    };
  }, [path]);

  function failed(e: unknown) {
    if (e instanceof ApiError && e.code === 'invalid_edition')
      setError('无法读取新版，请检查文件是否完整、格式是否受支持。');
    else if (e instanceof ApiError && e.code === 'expired_edition') setError('预览已失效，请重新选择文件。');
    else if (e instanceof ApiError && e.status === 409)
      setError('书籍、笔记或目标版本已变化，请关闭详情后重新核对。');
    else setError(shelfError(e));
    for (const key of ['books', 'book', 'notes']) void client.invalidateQueries({ queryKey: [key] });
  }

  async function inspect(selected: File) {
    cancel(path, token.current);
    token.current = undefined;
    setFile(selected);
    setPreview(undefined);
    setProgress(false);
    setNotes(false);
    setBusy(true);
    setError('');
    try {
      checkUploadSize(selected);
      upload.current = new AbortController();
      const result = await requestJson<Preview>(path + '/preview', {
        method: 'POST',
        headers: {
          'X-Filename': encodeURIComponent(selected.name),
          'X-Anx-File-Size': String(selected.size),
          'X-Anx-Book-Version': String(book.serverSeq),
          'Content-Type': 'application/octet-stream',
        },
        signal: upload.current.signal,
        body: selected,
      });
      if (result.relation === 'new') {
        if (!active.current) return cancel(path, result.token);
        token.current = result.token;
      }
      setPreview(result);
    } catch (e) {
      if (active.current) failed(e);
    } finally {
      upload.current = undefined;
      setBusy(false);
    }
  }

  async function save() {
    if (!file || !preview || busy) return;
    setBusy(true);
    setError('');
    try {
      if (preview.relation === 'repair') {
        await api.importBookFile(file, undefined, book.bookKey);
        done('已补齐原件，保留原进度和笔记。');
      } else if (preview.relation === 'new') {
        await requestJson(path, {
          method: 'POST',
          body: JSON.stringify({ token: preview.token, copyProgress, copyNotes }),
        });
        token.current = undefined;
        done('新版已另存，旧书及其记录均已保留。');
      }
    } catch (e) {
      cancel(path, token.current);
      token.current = undefined;
      setPreview(undefined);
      failed(e);
    } finally {
      setBusy(false);
    }
  }

  return (
    <ShelfDialog title="另存新版" close={close} busy={busy && !!preview}>
      <fieldset disabled={busy} className="min-w-0 space-y-3 [overflow-wrap:anywhere]">
        <p>
          旧书《{book.title}》 ·{' '}
          {book.convertedFromTxt ? 'TXT 转 EPUB' : format(book.filePath) || book.format.toUpperCase()} ·{' '}
          {book.hasFile ? size(book.fileSizeBytes) : '缺原件'}
        </p>
        <p>选择文件后上传到当前书库预览，10 分钟内有效。确认前不会新增书籍。</p>
        <label className={pill + ' cursor-pointer'}>
          {file ? '重新选择文件' : '选择新版文件'}
          <input
            type="file"
            className="sr-only"
            aria-label="选择新版文件"
            accept=".epub,.pdf,.mobi,.azw3,.fb2,.fb2.zip,.txt"
            onChange={(e) => {
              const selected = e.target.files?.[0];
              e.target.value = '';
              if (selected) void inspect(selected);
            }}
          />
        </label>
        {file && (
          <p>
            所选文件《{file.name}》 · {format(file.name)} · {size(file.size)}
          </p>
        )}
        {busy && <p role="status">{preview ? '正在保存…' : '正在上传并核对文件…'}</p>}
        {error && <p role="alert">{error}</p>}
        {preview?.relation === 'same' && (
          <p>文件与旧书相同，无需另存。{!book.hasFile && '请确认原件格式和文件扩展名。'}</p>
        )}
        {preview?.relation === 'duplicate' && (
          <p>书库或最近删除中已有《{preview.otherTitle}》，不会重复导入或合并记录。</p>
        )}
        {preview?.relation === 'repair' && (
          <>
            <p>文件与缺失的原件相同，可直接补回，保留进度和笔记。</p>
            <button className={primary} onClick={save}>
              补回原件
            </button>
          </>
        )}
        {preview?.relation === 'new' && (
          <>
            <p>
              文件内容不同。保留旧书，另存《{book.title}
              （新版）》，沿用书目信息、封面和文件夹。阅读时长、标签和会话留在旧书。
            </p>
            <p>
              旧书已读 {shelfPercent(book)}%，共 {preview.noteCount} 条笔记与想法，其中{' '}
              {preview.annotationCount} 条批注或书签。
            </p>
            {preview.compatible ? (
              <>
                <p>
                  文件格式相同，章节或页码仍可能变化。请核对新版位置。仅复制云库已有记录，待同步修改仍留在旧书。
                </p>
                <label className="flex min-h-10 items-center gap-2">
                  <input
                    type="checkbox"
                    checked={copyProgress}
                    onChange={(e) => setProgress(e.target.checked)}
                  />
                  复制阅读进度
                </label>
                <label className="flex min-h-10 items-center gap-2">
                  <input
                    type="checkbox"
                    disabled={!preview.noteCount}
                    checked={copyNotes}
                    onChange={(e) => setNotes(e.target.checked)}
                  />
                  复制笔记、想法和书签
                </label>
              </>
            ) : (
              <p>格式或分章方式改变，新版从头阅读，进度和笔记只保留在旧书。</p>
            )}
            <button className={primary} onClick={save}>
              保留旧书并另存新版
            </button>
          </>
        )}
      </fieldset>
    </ShelfDialog>
  );
}

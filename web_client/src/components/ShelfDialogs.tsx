import { useEffect, useRef, useState, type ReactNode } from 'react';
import { useQueryClient } from '@tanstack/react-query';
import { ArrowDown, ArrowUp, Trash2, X } from 'lucide-react';
import { useNavigate } from 'react-router-dom';
import { ApiError, libraryUrl, requestJson } from '../api/client';
import { shelfImports } from '../api/shelfImports';
import { finishImportReport } from './ImportReport';
import { notify } from './Notifications';
import type { CloudBook, CloudGroup, CloudTag } from '../api/types';
import { TrashActions } from './TrashActions';
import { BookDescription } from './BookDescription';
import { BookEdition } from './BookEdition';
import { BookReadingHistory } from './BookReadingHistory';
import { useSharedPreferences } from '../theme/sharedPreferences';
import { embeddedCover } from '../utils/bookCover';
import { requestOnlineExport } from '../onlineExport';
import {
  importError,
  originalDownload,
  nativeBookName,
  repairAccept,
  readable,
  pageLabel,
  root,
  shelfProgressLabel,
  toggleKey,
  shelfFolders,
  inShelf,
  shelfViews,
  type ShelfView,
} from '../utils/shelf';
import { formatDuration, ShelfCover } from './BookCard';

export const pill =
  'inline-flex min-h-10 items-center justify-center gap-1.5 rounded-full border border-[var(--anx-outline-variant)] bg-[var(--anx-surface-container)] px-3 text-[13px] disabled:opacity-50';
export const primary =
  'inline-flex min-h-10 items-center justify-center gap-1.5 rounded-full bg-[var(--anx-primary)] px-4 text-sm text-[var(--anx-on-primary)] disabled:opacity-50';
export const choice = (active: boolean) =>
  active
    ? 'inline-flex min-h-10 items-center justify-center gap-1.5 rounded-full bg-[var(--anx-primary-container)] px-3 text-[13px] font-medium text-[var(--anx-on-primary-container)]'
    : pill;
const field =
  'mt-1 block w-full min-w-0 rounded-xl border border-[var(--anx-outline-variant)] bg-[var(--anx-surface)] p-2.5 text-sm';

export function ShelfDialog({
  title,
  close,
  children,
  busy = false,
}: {
  title: string;
  close: () => void;
  children: ReactNode;
  busy?: boolean;
}) {
  const ref = useRef<HTMLDialogElement>(null);
  useEffect(() => {
    const dialog = ref.current!;
    dialog.showModal();
    return () => dialog.close();
  }, []);
  return (
    <dialog
      ref={ref}
      aria-label={title}
      onCancel={(e) => {
        // React delivers a nested dialog's cancel to its ancestors as well.
        // Esc in a conflict review must leave the share card and its draft open.
        if (e.target !== e.currentTarget) return;
        e.preventDefault();
        e.stopPropagation();
        if (!busy) close();
      }}
      className="anx-panel m-auto max-h-[92dvh] w-[min(94vw,34rem)] overflow-y-auto p-4 text-sm shadow-xl backdrop:bg-black/40"
    >
      <header className="mb-3 flex items-center justify-between">
        <h2 className="min-w-0 text-lg font-semibold [overflow-wrap:anywhere]">{title}</h2>
        <button disabled={busy} onClick={close} className="p-2" aria-label="关闭">
          <X size={20} />
        </button>
      </header>
      {children}
    </dialog>
  );
}

export function shelfError(e: unknown) {
  if (e instanceof ApiError) {
    if (e.code === 'no_original_cover') return '无法从原件提取封面，尚未保存修改。请检查原件或自行选图。';
    if (e.code === 'chunk_conflict') return '文件与已接收的内容不同。请选择原文件，或取消旧任务后重新导入。';
    if (e.code === 'no_web_crypto' || e.code === 'upload_in_use' || e.code === 'upload_pending') return e.message;
    if (e.code === 'upload_not_found') return '上传已过期，请重新选择原文件。';
    if (e.code === 'upload_conflict') return '上传目标已变化，请取消旧任务后重新选择文件。';
    if (e.code === 'device_changed' || e.code === 'library_changed' || (e.status === 401 && e.code === 'unauthorized'))
      return '登录状态已变化，请重新打开当前书库后再试。';
    if (e.code === 'sha256_mismatch') return '文件校验不通过，请检查原件后重新选择。';
    if (e.code === 'upload_write_failed') return '服务器未能保存文件，请检查存储空间和写入权限后重试。';
    if (e.code === 'upload_size_unrepresentable') return '文件过大，网页和服务器无法精确核对文件大小。';
    if (e.code === 'upload_metadata_too_large') return '上传任务信息超过 16 KiB，请尝试缩短文件名。';
    if (e.code === 'upload_length_exceeded') return '上传内容超过申报的长度，请检查原文件后重新选择。';
    if (e.code === 'file_too_large') return '上传请求超过当时允许的大小，请核对文件大小和服务器设置。';
    if (e.code === 'invalid_size' || e.code === 'upload_interrupted')
      return '文件未传完整，请重新选择原文件并重试。';
    if (e.code === 'inbox_read_failed') return '无法读取所选文件，请检查扫描目录和文件读取权限。';
    if (e.code === 'fb2_edition_limit') return '解压后的文档超过旧版 FB2 换版校验上限，请在新版重新选择文件。';
    if (e.code === 'fb2_unavailable') return '本地 FB2 解析程序不可用，请检查服务端程序和可用资源后重试。';
    if (e.code === 'edition_epub_unreadable') return '无法校验 EPUB 的目录或章节，请检查文件是否完整。';
    if (e.code === 'edition_pdf_unreadable') return '无法读取 PDF 首页，请检查原件是否加密、损坏或服务器缺少 PDF 工具。';
    if (e.code === 'edition_txt_unreadable') return 'TXT 正文为空、含无效控制字符或编码无法识别。';
    if (e.code === 'inbox_changed') return '文件或扫描凭据已变化，请重新扫描后选择。';
    if (e.code === 'invalid_edition') return '无法读取新版，请检查原件格式和完整性。';
    if (e.code === 'edition_changed') return '新版、原书或笔记已变化，请重新核对。';
    if (e.code === 'group_changed') return '导入的文件夹已变化，请重新选择。';
    if (e.code === 'invalid_book') return '文件为空、损坏或不支持此格式。';
    if (e.code === 'different_edition') return '文件与原书内容不符，请选择相同版本的原件。';
    if (e.code === 'book_changed') return '书目已变动，请返回书架或回收站核对。';
    if (e.code === 'has_children') return '请先移出子文件夹。';
    if (e.code === 'duplicate_folder_book') return '书籍架已有同名文件夹，请换个名字。';
    if (e.code === 'duplicate_folder_comic') return '漫画架已有同名文件夹，请换个名字。';
    if (e.code === 'duplicate_folder_mixed') return '两架共用的文件夹已有此名称，请换个名字。';
    if (e.code === 'duplicate_folder_unassigned') return '未归类空文件夹中已有此名称，请先在管理文件夹中归类。';
    if (e.code === 'wrong_shelf') return '文件夹不属于当前书架，请重新选择。';
    if (e.code === 'duplicate') return '名称已存在，请换个名字。';
    if (e.status === 410) return '已过 30 天恢复期，请重新导入原件。';
    if (e.code === 'book_details_too_large') return '书籍详情和封面合计超过 8 MiB，请缩小封面或减少详情内容。';
    if (e.code === 'book_details_refused') return '书籍详情请求过大，请检查服务器或反向代理的单次请求限制。';
    if (e.status === 413) return '请求过大，请检查服务器或反向代理的单次请求限制。';
    if (e.status === 409) return '其他设备已修改内容，请重新打开核对。';
  }
  return '操作未完成，请检查连接和文件后重试。';
}

export async function patchDetails(book: CloudBook, patch: Record<string, unknown>) {
  const body = JSON.stringify({ metaHlc: book.metaHlc, ...patch });
  try {
    return await requestJson<CloudBook>('/api/books/' + encodeURIComponent(book.bookKey), { method: 'PATCH', body });
  } catch (error) {
    // Older servers used the same code for details and uploads. An upstream
    // An upstream 413 alone doesn't tell us the actual request size limit.
    if (error instanceof ApiError && error.status === 413 && error.code === 'file_too_large')
      throw new ApiError(413, 'book_details_refused', '书籍详情请求过大。');
    throw error;
  }
}

export function TagChoice({ tag, selected, click }: { tag: CloudTag; selected: boolean; click: () => void }) {
  return (
    <button
      type="button"
      className={choice(selected) + ' max-w-full'}
      aria-pressed={selected}
      onClick={click}
    >
      <span
        className="h-3 w-3 shrink-0 rounded-full border border-black/10"
        style={{ background: tagColor(tag) }}
      />
      <span className="truncate">{tag.name}</span>
      {selected && ' ✓'}
    </button>
  );
}
function tagColor(tag?: CloudTag) {
  return tag?.colorValue == null
    ? '#377e68'
    : '#' + (tag.colorValue & 0xffffff).toString(16).padStart(6, '0');
}

async function coverImage(file: Blob) {
  const url = URL.createObjectURL(file);
  try {
    const image = new Image();
    image.src = url;
    await image.decode();
    const scale = Math.min(1, 1600 / Math.max(image.width, image.height));
    const canvas = document.createElement('canvas');
    canvas.width = Math.max(1, Math.round(image.width * scale));
    canvas.height = Math.max(1, Math.round(image.height * scale));
    const context = canvas.getContext('2d')!;
    context.fillStyle = 'white';
    context.fillRect(0, 0, canvas.width, canvas.height);
    context.drawImage(image, 0, 0, canvas.width, canvas.height);
    return canvas.toDataURL('image/jpeg', 0.9);
  } finally {
    URL.revokeObjectURL(url);
  }
}

type DialogProps = { close: () => void; done: (message: string) => void };
export function BookDetail({
  book,
  books,
  groups,
  tags,
  close,
  done,
  open,
  openNotes,
}: {
  book: CloudBook;
  books: CloudBook[];
  groups: CloudGroup[];
  tags: CloudTag[];
  open: () => void;
  openNotes?: () => void;
} & DialogProps) {
  const navigate = useNavigate();
  const client = useQueryClient();
  const prefs = useSharedPreferences('shelf');
  const destinations = shelfFolders(groups, books, inShelf(book, 'comic') ? 'comic' : 'book').visible;
  const [edition, setEdition] = useState(false);
  const [deleting, setDeleting] = useState(false);
  const [restore, setRestore] = useState(false);
  const [newTag, setNewTag] = useState(false);
  const [title, setTitle] = useState(book.title),
    [author, setAuthor] = useState(book.author),
    [description, setDescription] = useState(book.description ?? '');
  const [rating, setRating] = useState(book.rating),
    [groupKey, setGroup] = useState(book.groupKey),
    [keys, setKeys] = useState(book.tagKeys);
  const [error, setError] = useState(''),
    [busy, setBusy] = useState(false),
    [image, setImage] = useState('');
  const errorMessage = useRef<HTMLParagraphElement>(null);
  useEffect(() => {
    if (error) errorMessage.current?.scrollIntoView({ block: 'nearest' });
  }, [error]);
  const plainText = ['txt', 'md', 'markdown'].includes(book.format.toLowerCase());
  const original = libraryUrl('/api/books/' + encodeURIComponent(book.bookKey) + '/original');
  const { fileName, mimeType } = originalDownload(book, title);
  const dirty =
    title !== book.title ||
    author !== book.author ||
    description !== (book.description ?? '') ||
    rating !== book.rating ||
    groupKey !== book.groupKey ||
    restore ||
    image ||
    keys !== book.tagKeys;
  const leave = () => !dirty || window.confirm('放弃尚未保存的书籍修改？');
  async function run(action: () => Promise<unknown>, msg: string) {
    setBusy(true);
    setError('');
    try {
      await action();
      done(msg);
    } catch (e) {
      setError(shelfError(e));
      if (e instanceof ApiError && e.status === 409)
        for (const key of ['books', 'groups', 'tags']) void client.invalidateQueries({ queryKey: [key] });
    } finally {
      setBusy(false);
    }
  }
  return (
    <ShelfDialog
      title="书籍详情"
      close={() => {
        if (leave()) close();
      }}
      busy={busy}
    >
      <fieldset disabled={busy} className="min-w-0 space-y-3">
        <div className="flex items-start gap-4">
          <div className="w-24 shrink-0">
            <div className="aspect-[5/7] overflow-hidden rounded-lg">
              {image ? (
                <img className="h-full w-full object-contain" src={image} alt="新封面" />
              ) : (
                <ShelfCover book={book} display={prefs.values} />
              )}
            </div>
            <label className={pill + ' mt-2 w-full cursor-pointer'}>
              {book.hasCover ? '更换封面' : '补封面'}
              <input
                aria-label="选择封面"
                className="sr-only"
                type="file"
                accept="image/png,image/jpeg,image/webp"
                onChange={async (e) => {
                  const file = e.target.files?.[0];
                  e.target.value = '';
                  if (!file) return;
                  setBusy(true);
                  setError('');
                  try {
                    setImage(await coverImage(file));
                    setRestore(false);
                  } catch {
                    setError('无法读取封面，请选择 JPEG、PNG 或 WebP 图片。');
                  } finally {
                    setBusy(false);
                  }
                }}
              />
            </label>
            {readable(book) && !plainText && (
              <button
                className="mt-1 min-h-9 w-full text-xs text-[var(--anx-primary)]"
                onClick={async () => {
                  if (restore || image) {
                    setRestore(false);
                    setImage('');
                    setError('');
                    return;
                  }
                  setError('');
                  if (['mobi', 'azw3', 'fb2'].includes(book.format)) {
                    setBusy(true);
                    try {
                      const blob = await embeddedCover(book);
                      if (!blob) throw new Error();
                      setImage(await coverImage(blob));
                    } catch (e) {
                      setError(
                        e instanceof ApiError ? shelfError(e) : '无法从原件提取封面，当前封面已保留。',
                      );
                    } finally {
                      setBusy(false);
                    }
                  } else {
                    setRestore(true);
                  }
                }}
              >
                {restore || image ? '取消封面修改' : '恢复原封面'}
              </button>
            )}
          </div>
          <div className="min-w-0 flex-1 space-y-2">
            <label className="block">
              书名
              <input className={field} value={title} onChange={(e) => setTitle(e.target.value)} />
            </label>
            <label className="block">
              作者
              <input className={field} value={author} onChange={(e) => setAuthor(e.target.value)} />
            </label>
          </div>
        </div>
        {restore && <p role="status">保存时将从原件重新提取封面，提取失败会保留当前封面。</p>}
        <div className="grid grid-cols-2 gap-3">
          <label>
            所在文件夹
            <select className={field} value={groupKey} onChange={(e) => setGroup(e.target.value)}>
              <option value={root}>根目录</option>
              {destinations.map((g) => (
                <option key={g.groupKey} value={g.groupKey}>
                  {g.name}
                </option>
              ))}
            </select>
          </label>
          <label>
            评分
            <select className={field} value={rating} onChange={(e) => setRating(Number(e.target.value))}>
              {Array.from({ length: 11 }, (_, i) => (
                <option key={i} value={i / 2}>
                  {i ? i / 2 + ' 星' : '未评分'}
                </option>
              ))}
            </select>
          </label>
        </div>
        <div className="flex flex-wrap items-center gap-1.5">
          标签{' '}
          {tags.map((t) => (
            <TagChoice
              key={t.tagKey}
              tag={t}
              selected={keys.includes(t.tagKey)}
              click={() => setKeys(toggleKey(keys, t.tagKey))}
            />
          ))}
          <button type="button" className={pill} onClick={() => setNewTag(true)}>
            新建标签
          </button>
        </div>
        <BookDescription initial={description} onChange={setDescription} className={field} />
        <div className="flex flex-wrap items-center gap-2 text-xs">
          <span className="min-w-0 [overflow-wrap:anywhere]">
            {book.convertedFromTxt ? 'TXT 转 EPUB' : book.format.toUpperCase()} · {pageLabel(book)}已读{' '}
            {shelfProgressLabel(book)} · {formatDuration(book.totalReadingSeconds)}
          </span>
          <button
            className="min-h-9 text-[var(--anx-primary)]"
            onClick={() => {
              if (!leave()) return;
              if (openNotes) openNotes();
              else navigate('/notes?book=' + encodeURIComponent(book.bookKey));
            }}
          >
            {book.noteCount} 条笔记与想法 ›
          </button>
        </div>
        <BookReadingHistory book={book} books={books} />
        {!book.hasFile && (
          <div className="rounded-xl bg-[var(--anx-primary-container)] p-3">
            缺原件，进度和笔记已保留。导入相同版本即可补齐。
            {book.fileMd5 && (
              <label className={pill + ' mt-1 cursor-pointer'}>
                补原件
                <input
                  aria-label="补原件"
                  accept={repairAccept(book)}
                  className="sr-only"
                  type="file"
                  onChange={(e) => {
                    const file = e.target.files?.[0];
                    e.target.value = '';
                    if (!file) return;
                    const invalid = importError(file.name, book.format === 'cbz' ? 'comic' : 'book', book);
                    if (invalid) return setError(invalid);
                    if (!leave()) return;
                    const queue = shelfImports(client, value => finishImportReport(client, 'shelf', value), shelfError);
                    queue.add([file], {
                      view: book.format === 'cbz' ? 'comic' : 'book',
                      destination: book.groupKey, folder: '补《' + book.title + '》原件',
                      repairKey: book.bookKey, accept: repairAccept(book),
                    }, books);
                    close();
                    if (!window.location.pathname.startsWith('/read/')) notify('正在补原件，可在书架查看进度。');
                  }}
                />
              </label>
            )}
          </div>
        )}
        {error && <p ref={errorMessage} role="alert">{error}</p>}
        <footer className="flex flex-wrap items-center justify-end gap-x-1.5 gap-y-2 whitespace-nowrap border-t border-[var(--anx-outline-variant)] pt-3 max-[375px]:[&>*:not(:first-child)]:px-2">
          {!book.isDeleted && (
            <button
              className="mr-auto inline-flex min-h-10 items-center gap-1 text-[13px] text-[var(--anx-error)]"
              onClick={() => {
                if (leave()) setDeleting(true);
              }}
            >
              <Trash2 size={16} />
              移至回收站
            </button>
          )}
          {book.hasFile && (
            <a
              href={original}
              download={fileName}
              className={pill}
              onClick={(event) => {
                event.preventDefault();
                void requestOnlineExport({
                  kind: 'bookOriginal',
                  bookKey: book.bookKey,
                  expectedSha256: book.fileSha256 || '',
                  fileName: nativeBookName(fileName),
                  mimeType,
                }, () => {
                  const anchor = document.createElement('a');
                  anchor.href = original;
                  anchor.download = fileName;
                  anchor.click();
                });
              }}
            >
              下载原件
            </a>
          )}
          {!book.isDeleted && book.format !== 'cbz' && (
            <button
              className={pill}
              onClick={() => (dirty ? setError('请先保存书籍修改，再另存新版。') : setEdition(true))}
            >
              另存新版
            </button>
          )}
          {readable(book) && (
            <button
              className={pill}
              onClick={() => {
                if (leave()) open();
              }}
            >
              {openNotes ? '返回阅读' : '打开阅读'}
            </button>
          )}
          <button
            className={primary}
            disabled={!title.trim() || !dirty}
            onClick={() =>
              void run(
                () =>
                  patchDetails(book, {
                    ...(title.trim() === book.title ? {} : { title: title.trim() }),
                    ...(author === book.author ? {} : { author }),
                    ...(description === (book.description ?? '') ? {} : { description }),
                    ...(rating === book.rating ? {} : { rating }),
                    ...(groupKey === book.groupKey ? {} : { groupKey }),
                    ...(image || restore
                      ? {
                          coverJpeg: image.split(',')[1],
                          restoreCover: restore,
                          expectedFileSha256: book.fileSha256 ?? null,
                          expectedCoverSha256: book.coverSha256 ?? null,
                        }
                      : {}),
                    addTags: keys.filter((k) => !book.tagKeys.includes(k)),
                    removeTags: book.tagKeys.filter((k) => !keys.includes(k)),
                  }),
                '已保存书籍详情。',
              )
            }
          >
            {busy ? '正在处理…' : '保存修改'}
          </button>
        </footer>
      </fieldset>
      {deleting && (
        <TrashActions
          selection={{ books: [book], action: 'trash' }}
          close={() => setDeleting(false)}
          done={close}
        />
      )}
      {edition && <BookEdition book={book} done={done} close={() => setEdition(false)} />}
      {newTag && (
        <TaxonEditor
          target={{ kind: 'tags' }}
          close={() => setNewTag(false)}
          createdTag={(tag) => {
            setKeys((previous) => [...new Set([...previous, tag.tagKey])]);
            client.setQueryData<{ tags: CloudTag[] }>(
              ['tags'],
              (data) =>
                data && {
                  tags: [...data.tags.filter((t) => t.tagKey !== tag.tagKey), tag],
                },
            );
          }}
          done={() => {
            setNewTag(false);
            void client.invalidateQueries({ queryKey: ['tags'] });
          }}
        />
      )}
    </ShelfDialog>
  );
}

export type Taxon =
  | { kind: 'tags'; item?: CloudTag }
  | { kind: 'groups'; item?: CloudGroup; books?: CloudBook[] };
export function TaxonEditor({
  target,
  close,
  done,
  createdTag,
  choices,
  view,
}: { target: Taxon; view?: ShelfView; choices?: CloudBook[]; createdTag?: (tag: CloudTag) => void } & DialogProps) {
  const { kind, item } = target;
  const [picked, setPicked] = useState(() => (target.kind === 'groups' ? (target.books ?? []) : []));
  const [search, setSearch] = useState('');
  const client = useQueryClient();
  const tag = kind === 'tags',
    label = tag ? '标签' : '文件夹';
  const [name, setName] = useState(item?.name ?? ''),
    [color, setColor] = useState(tagColor(tag ? item : undefined));
  const [busy, setBusy] = useState(false),
    [error, setError] = useState('');
  async function submit(remove = false) {
    if (
      remove &&
      !window.confirm(
        (tag ? '删除「' : '解散文件夹「') +
          item?.name +
          '」？' +
          (tag
            ? '将从全库 ' + (item?.bookCount ?? '未知数量的') + ' 本书移除此标签（含回收站）。'
            : item?.shelf === 'mixed'
              ? '书籍和漫画都会回到各自书架的根目录，保留书目和笔记。'
              : '全部成员会移回本架根目录，保留书目和笔记。'),
      )
    )
      return;
    setBusy(true);
    setError('');
    try {
      const url = '/api/' + kind + (item ? '/' + encodeURIComponent(tag ? item.tagKey : item.groupKey) : '');
      const result = await requestJson<CloudTag>(url, {
        method: remove ? 'DELETE' : item ? 'PATCH' : 'POST',
        body: JSON.stringify({
          name: remove ? item?.name : name.trim(),
          hlc: item?.hlc,
          shelf: !tag && !item ? view : undefined,
          ...(tag && remove ? { bookCount: item?.bookCount, usageSeq: item?.usageSeq } : {}),
          books: !tag && !item ? Object.fromEntries(picked.map((b) => [b.bookKey, b.metaHlc])) : undefined,
          colorValue: tag ? parseInt('ff' + color.slice(1), 16) : undefined,
        }),
      });
      if (tag && !item) createdTag?.(result);
      done(!tag && remove ? '文件夹已解散，书已移回书架。' : label + (remove ? '已删除' : '已保存'));
    } catch (e) {
      setError(shelfError(e));
      if (e instanceof ApiError && e.status === 409)
        for (const key of ['books', 'groups', 'tags']) void client.invalidateQueries({ queryKey: [key] });
    } finally {
      setBusy(false);
    }
  }
  return (
    <ShelfDialog title={(item ? '编辑' : '新建') + label} close={close} busy={busy}>
      <form
        onSubmit={(e) => {
          e.preventDefault();
          void submit();
        }}
        className="space-y-4"
      >
        {!tag && !item && view && <p>新文件夹属于{shelfViews[view]}架。清空后仍可在本架管理。</p>}
        {!tag && item?.shelf === 'mixed' && (
          <p role="note">此文件夹由书籍架和漫画架共用。重命名或解散会同时影响两架。</p>
        )}
        {!tag && !choices && target.books && (
          <p className="[overflow-wrap:anywhere]">
            将{target.books.map((b) => '《' + b.title + '》').join('和')}移入新文件夹。
          </p>
        )}
        <label className="block">
          {label}名
          <input
            className={field}
            autoFocus
            required
            value={name}
            onChange={(e) => setName(e.target.value)}
          />
        </label>
        {!tag && !item && choices && choices.length > 0 && (
          <fieldset disabled={busy}>
            <legend>移入本架的书（已选 {picked.length} 本，可不选）</legend>
            <input
              type="search"
              className={field}
              placeholder="筛选书名或作者"
              value={search}
              onChange={(e) => setSearch(e.target.value)}
            />
            <div className="mt-2 max-h-[35dvh] overflow-y-auto">
              {choices
                .filter((b) => (b.title + ' ' + b.author).toLowerCase().includes(search.trim().toLowerCase()))
                .map((b) => {
                  const checked = picked.some((x) => x.bookKey === b.bookKey);
                  return (
                    <label
                      key={b.bookKey}
                      className="flex min-h-10 items-center gap-2 [overflow-wrap:anywhere]"
                    >
                      <input
                        type="checkbox"
                        checked={checked}
                        onChange={() =>
                          setPicked(checked ? picked.filter((x) => x.bookKey !== b.bookKey) : [...picked, b])
                        }
                      />
                      {b.title} <small>{b.author}</small>
                    </label>
                  );
                })}
            </div>
          </fieldset>
        )}
        {tag && (
          <label className="flex items-center gap-3">
            标签颜色
            <input type="color" value={color} onChange={(e) => setColor(e.target.value)} />
          </label>
        )}
        {error && <p role="alert">{error}</p>}
        <div className="flex justify-between">
          {item && (
            <button type="button" disabled={busy} onClick={() => void submit(true)} className={pill}>
              {tag ? '删除标签' : '解散文件夹'}
            </button>
          )}
          <button className={primary + ' ml-auto'} disabled={busy || !name.trim()}>
            保存
          </button>
        </div>
      </form>
    </ShelfDialog>
  );
}

export function saveOrder(folder: CloudGroup, view: ShelfView, keys: string[]) {
  return requestJson('/api/groups/' + encodeURIComponent(folder.groupKey), {
    method: 'PATCH',
    body: JSON.stringify({
      manualOrder: JSON.stringify(keys),
      orderShelf: view,
      hlc: folder.hlc,
    }),
  });
}

export function FolderOrder({
  folder,
  books,
  view,
  manual,
  done,
  close,
}: DialogProps & { folder: CloudGroup; books: CloudBook[]; view: ShelfView; manual: boolean }) {
  const [rows, setRows] = useState(books);
  const [busy, setBusy] = useState(false);
  const [error, setError] = useState('');
  const client = useQueryClient();
  function move(from: number, to: number) {
    if (from < 0 || from === to || busy) return;
    const next = [...rows];
    next.splice(to, 0, ...next.splice(from, 1));
    setRows(next);
  }
  async function submit(reset: boolean) {
    setBusy(true);
    try {
      await saveOrder(folder, view, reset ? [] : rows.map((b) => b.bookKey));
      done(reset ? '已恢复书架排序。' : '已保存文件夹顺序。');
    } catch (e) {
      setError(shelfError(e));
      void client.invalidateQueries({ queryKey: ['groups'] });
      void client.invalidateQueries({ queryKey: ['books'] });
    } finally {
      setBusy(false);
    }
  }
  return (
    <ShelfDialog title="手动排序" close={close} busy={busy}>
      <p className="mb-2 [overflow-wrap:anywhere]">
        {folder.name} · 本架 {rows.length} 本。只调整本架的顺序。
      </p>
      <ol className="max-h-[55dvh] overflow-y-auto">
        {rows.map((book, i) => (
          <li
            key={book.bookKey}
            draggable={!busy}
            onDragStart={(e) => e.dataTransfer.setData('application/x-anx-folder-volume', book.bookKey)}
            onDragOver={(e) => e.preventDefault()}
            onDrop={(e) => {
              e.preventDefault();
              e.stopPropagation();
              move(
                rows.findIndex(
                  (b) => b.bookKey === e.dataTransfer.getData('application/x-anx-folder-volume'),
                ),
                i,
              );
            }}
            className="flex items-center gap-2 border-b border-[var(--anx-outline-variant)]"
          >
            <span className="tabular-nums opacity-70">{i + 1}</span>
            <span className="min-w-0 flex-1 [overflow-wrap:anywhere]">{book.title}</span>
            <button
              className="p-3 disabled:opacity-30"
              disabled={!i || busy}
              aria-label="前移"
              onClick={() => move(i, i - 1)}
            >
              <ArrowUp size={16} />
            </button>
            <button
              className="p-3 disabled:opacity-30"
              disabled={i === rows.length - 1 || busy}
              aria-label="后移"
              onClick={() => move(i, i + 1)}
            >
              <ArrowDown size={16} />
            </button>
          </li>
        ))}
      </ol>
      {error && <p role="alert">{error}</p>}
      <footer className="mt-3 flex flex-wrap justify-end gap-2">
        {manual && (
          <button disabled={busy} className={pill + ' mr-auto'} onClick={() => void submit(true)}>
            恢复书架排序
          </button>
        )}
        <button disabled={busy} className={pill} onClick={close}>
          取消
        </button>
        <button disabled={busy} className={primary} onClick={() => void submit(false)}>
          保存顺序
        </button>
      </footer>
    </ShelfDialog>
  );
}

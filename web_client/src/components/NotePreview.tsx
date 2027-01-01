import { extractPdfPageNumber, isIndependentNote, pdfReadingLocator } from '../reader/locators';
import { useNavigate } from 'react-router-dom';
import type { CloudBook, CloudNote } from '../api/types';
import { PdfOriginalPages } from '../reader/PdfOriginalPages';
import { PdfRegionThumbnail } from '../reader/PdfRegionThumbnail';
import { describeNoteLocation } from '../utils/notesExport';
import { readable } from '../utils/shelf';
import { primary, ShelfDialog } from './ShelfDialogs';

export type NoteExcerpt = Pick<CloudNote, 'bookKey' | 'cfi' | 'content' | 'chapter'>;

export function NotePreview({
  note,
  book,
  close,
  onContinue,
}: {
  note: NoteExcerpt;
  book?: CloudBook;
  close: () => void;
  onContinue?: () => string;
}) {
  const navigate = useNavigate();
  const read = (cfi: string, source: CloudBook) => {
    const params = new URLSearchParams({ cfi: source.format.toLowerCase() === 'pdf' ? pdfReadingLocator(cfi) : cfi });
    if (source.fileSha256) params.set('sha', source.fileSha256);
    navigate('/read/' + encodeURIComponent(note.bookKey) + '?' + params,
      onContinue ? { state: { notesPage: onContinue() } } : undefined);
  };
  return (
    <ShelfDialog title="出处预览" close={close}>
      <h3 className="font-semibold [overflow-wrap:anywhere]">
        {book?.title ?? note.bookKey} · {describeNoteLocation(note, book)}
      </h3>
      <p className="mt-1 text-xs opacity-70">
        {book?.author} · {book?.format.toUpperCase()} · 版本 {note.bookKey.slice(-10)}
      </p>
      <blockquote className="my-4 max-h-[50dvh] overflow-auto whitespace-pre-wrap rounded-xl bg-[var(--anx-surface)] p-4 leading-relaxed [overflow-wrap:anywhere]">
        <PdfRegionThumbnail bookKey={note.bookKey} cfi={note.cfi} />
        {note.content || '本条记录没有保存原文片段。'}
      </blockquote>
      {isIndependentNote(note.cfi) ? (
        <p>独立读书笔记，没有对应的原文位置。</p>
      ) : book && readable(book) && note.cfi && (book.format.toLowerCase() !== 'pdf' || !!extractPdfPageNumber(note.cfi)) ? (
        <>
          {book.format.toLowerCase() === 'pdf' && (
            <PdfOriginalPages bookKey={note.bookKey} sha={book.fileSha256} locator={note.cfi}
              content={note.content} onRead={read} />
          )}
          <button className={primary} onClick={() => read(note.cfi, book)}>
            从这里继续读
          </button>
        </>
      ) : (
        <p>原件或位置不可用，请在书架核对。</p>
      )}
    </ShelfDialog>
  );
}

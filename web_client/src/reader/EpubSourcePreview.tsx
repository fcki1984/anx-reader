import { useState, type Ref } from 'react';
import { useNavigate } from 'react-router-dom';
import { api } from '../api/client';
import type { CloudBook } from '../api/types';
import type { NoteReference } from './noteReference';
import { ReferencePane, ReferencePicker } from './ReferencePane';
import type { DisplayRule } from './replaceNodes';
import { useEpubStyle } from './useEpubStyle';

async function replacements() {
  return (await api.listReadingData<DisplayRule>('replacements').catch(() => ({ items: [] }))).items;
}

// Keep the PDF reader and its discussion mounted behind this reference.
export function EpubSourcePreview({
  book,
  passage,
  backRef,
  onActivity,
  onBack,
  onClose,
}: {
  book: CloudBook;
  passage: NoteReference;
  backRef: Ref<() => void>;
  // The standalone notes page has no active reading session.
  onActivity?: () => void;
  onBack: () => void;
  onClose: () => void;
}) {
  const { cfg } = useEpubStyle();
  const navigate = useNavigate();
  const [choosing, setChoosing] = useState(false);
  const [source, setSource] = useState<{ book: CloudBook; passage?: NoteReference }>({ book, passage });
  return (
    <div className="fixed inset-0 z-50 flex bg-[var(--anx-surface)]">
      <ReferencePane
        key={JSON.stringify([source.book.bookKey, source.book.fileSha256, source.passage?.cfi])}
        book={source.book}
        passage={source.passage}
        fallback={source.book.lastReadPosition}
        cfg={cfg}
        fontUrl=""
        rules={replacements}
        backRef={backRef}
        onActivity={onActivity}
        onBack={onBack}
        onChange={() => setChoosing(true)}
        onClose={onClose}
        onOpenReference={(book, passage) => setSource({ book, passage })}
        onContinue={(current, cfi) => {
          const params = new URLSearchParams({ cfi, sha: current.fileSha256 || '' });
          navigate('/read/' + encodeURIComponent(current.bookKey) + '?' + params);
        }}
      />
      {choosing && (
        <ReferencePicker
          current={source.book}
          onClose={() => setChoosing(false)}
          onPick={(book) => {
            setChoosing(false);
            setSource({ book });
          }}
        />
      )}
    </div>
  );
}

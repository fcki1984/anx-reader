import { useState } from 'react';
import { onDemand } from '../components/onDemand';
import type { CloudBook } from '../api/types';
import { ReferenceDialog } from './ReferenceDialog';
import { extractPdfPageNumber } from './locators';
import type { PdfPreviewFocus } from './PdfReferencePreview';
import type { PdfSearchTarget } from './pdfSearch';

const CitationBook = onDemand(() => import('./CitationBook').then((m) => m.default), 'PDF 原页');

// Only open a file on demand. Leave the parent result and its scroll position
// mounted until the reader explicitly chooses to continue on a particular page.
export function PdfOriginalPages({ bookKey, sha, locator, content = '', match, onRead }: {
  bookKey: string;
  sha?: string | null;
  locator: string;
  content?: string;
  match?: PdfSearchTarget | Pick<PdfPreviewFocus, 'text' | 'offset'>;
  onRead: (cfi: string, book: CloudBook) => void;
}) {
  const [open, setOpen] = useState(false);
  const page = extractPdfPageNumber(locator);
  if (!page || !bookKey) return null;
  const focus = match && ('before' in match ? { page, text: match.text, source: match } : { page, ...match });
  return (
    <>
      <button type="button" className="p-2 font-semibold text-[var(--anx-primary)]" onClick={() => setOpen(true)}>
        预览 PDF 原页
      </button>
      {open && (
        <ReferenceDialog title="PDF 原页" guardReaderTouch onClose={() => setOpen(false)}>
          <CitationBook
            key={JSON.stringify([bookKey, sha, locator])}
            citation={{ bookKey, locator, chapter: '', excerpt: content }}
            sha={sha || undefined}
            pdfOnly
            focus={focus}
            onRead={(cfi, book) => {
              setOpen(false);
              onRead(cfi, book);
            }}
          />
        </ReferenceDialog>
      )}
    </>
  );
}

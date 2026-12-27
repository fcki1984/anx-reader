import { useState } from 'react';
import { libraryUrl } from '../api/client';
import { decodePdfRegionAnchor } from './locators';

// Both clients derive the crop from the original, so the note stays portable
// even when neither has the other client's disk cache.
export function PdfRegionThumbnail({ bookKey, cfi }: { bookKey: string; cfi: string }) {
  const region = decodePdfRegionAnchor(cfi);
  const [aspect, setAspect] = useState(0);
  const [failed, setFailed] = useState(false);
  if (!region || failed) return null;
  const { left, top, pageNumber, right, bottom } = region;
  const width = right - left,
    height = bottom - top;
  return (
    <div
      className="my-2 overflow-hidden rounded border"
      style={{
        width: aspect ? Math.min(280, 164 * aspect) : 180,
        maxWidth: '100%',
        aspectRatio: aspect || 2,
        borderColor: 'var(--anx-outline-variant)',
      }}
    >
      <img
        alt={`第 ${pageNumber} 页框选区域`}
        loading="lazy"
        onLoad={(e) =>
          setAspect((width * e.currentTarget.naturalWidth) / (height * e.currentTarget.naturalHeight))
        }
        onError={() => setFailed(true)}
        className="block max-w-none"
        style={{ width: 100 / width + '%', transform: `translate(${-100 * left}%, ${-100 * top}%)` }}
        src={libraryUrl(`/api/pdf/${encodeURIComponent(bookKey)}/thumbnail/${pageNumber}`)}
      />
    </div>
  );
}

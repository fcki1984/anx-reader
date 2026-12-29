import { ApiError, bookFileUrl } from '../api/client';
import type { CloudBook } from '../api/types';

const engine = import.meta.env.ANX_ENGINE_URL ?? '/foliate-js/src/';
const foliate = (name: string) => import(/* @vite-ignore */ engine + name + '.js');

// The server handles EPUB/PDF/CBZ in place. The other formats use the same
// local parsers as the reader, without opening a reader or starting its timer.
export async function embeddedCover(book: CloudBook): Promise<Blob | null> {
  const response = await fetch(bookFileUrl(book));
  if (!response.ok) throw new ApiError(response.status, 'file_missing', '');
  if (response.headers.get('etag') !== '"' + book.fileSha256 + '"')
    throw new ApiError(409, 'book_changed', '');
  let file = await response.blob();
  if (book.format === 'fb2') {
    if ((await file.slice(0, 2).text()) === 'PK') {
      const { ZipReader, BlobReader, BlobWriter } = await foliate('vendor/zip');
      const reader = new ZipReader(new BlobReader(file), { useWebWorkers: false });
      try {
        const entry = (await reader.getEntries()).find((e: { filename: string }) =>
          /\.fb2$/i.test(e.filename),
        );
        if (!entry || entry.uncompressedSize > 128 * 1024 * 1024) return null;
        file = await entry.getData(new BlobWriter());
      } finally {
        await reader.close();
      }
    }
    // Never follow an external href in a book's coverpage.
    const xml = new DOMParser().parseFromString(await file.text(), 'application/xml');
    const image = xml.querySelector('coverpage image');
    const href = image?.getAttributeNS('http://www.w3.org/1999/xlink', 'href') ?? image?.getAttribute('href');
    if (!href?.startsWith('#')) return null;
    const bin = xml.getElementById(href.slice(1));
    if (bin?.localName !== 'binary' || !bin.textContent) return null;
    return new Blob([Uint8Array.from(atob(bin.textContent), (ch) => ch.charCodeAt(0))], {
      type: bin.getAttribute('content-type') || 'image/jpeg',
    });
  }
  const [{ MOBI }, { unzlibSync }] = await Promise.all([foliate('mobi'), foliate('vendor/fflate')]);
  const edition = await new MOBI({ unzlib: unzlibSync }).open(file);
  try {
    return await edition.getCover();
  } finally {
    edition.destroy?.();
  }
}

import { nativeExport } from './nativeHost';

export type OnlineExportMessage = {
  kind: 'text' | 'image' | 'bookOriginal';
  fileName: string;
  mimeType: string;
  content?: string;
  base64?: string;
  bookKey?: string;
  expectedSha256?: string;
};

/** Use the native save dialog when embedded; null keeps browser behavior. */
export async function requestOnlineExport(
  message: OnlineExportMessage,
  browserFallback: () => void,
): Promise<boolean | null> {
  try {
    const result = await nativeExport(message as unknown as Record<string, unknown>);
    if (result !== null) return result;
  } catch {
    // A missing bridge is treated as an ordinary browser visit.
  }
  browserFallback();
  return null;
}

export function browserDownload(filename: string, blob: Blob) {
  const url = URL.createObjectURL(blob);
  const anchor = document.createElement('a');
  anchor.href = url;
  anchor.download = filename;
  document.body.appendChild(anchor);
  anchor.click();
  anchor.remove();
  window.setTimeout(() => URL.revokeObjectURL(url), 1000);
}

export function downloadTextFallback(filename: string, content: string, mimeType: string) {
  browserDownload(filename, new Blob([content], { type: mimeType }));
}

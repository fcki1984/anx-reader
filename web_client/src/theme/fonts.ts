import { useQuery } from '@tanstack/react-query';
import { discardRemovedFonts } from './fontResource';
import { api, libraryUrl } from '../api/client';

export const fontFormats = '.ttf,.otf,.woff,.woff2';

export async function digest(text: string, algorithm = 'SHA-256') {
  if (!crypto.subtle) throw Error('请使用 HTTPS 或本机地址来匹配资源和书籍。');
  const bytes = await crypto.subtle.digest(algorithm, new TextEncoder().encode(text));
  return Array.from(new Uint8Array(bytes), (b) => b.toString(16).padStart(2, '0')).join('');
}

const sourceHan = 'SourceHanSerifSC-Regular.otf';

export function cloudFontUrl(name: string, sha256?: string) {
  return libraryUrl('/api/assets/font/' + encodeURIComponent(name) + (sha256 ? '?v=' + sha256 : ''));
}

export { fetchFont } from './fontResource';

// The bundled face is selectable but not deletable. Settings uses the raw
// asset list so only files actually stored by the library can be removed.
export function readerFonts(items?: readonly { name: string; sha256?: string }[]) {
  // Wait for the list before choosing a source for a same-named cloud font.
  if (!items) return [];
  const fonts = items.map(({ name, sha256 }) => ({
    name,
    label: name,
    url: cloudFontUrl(name, sha256),
  }));
  if (!fonts.some((f) => f.name === sourceHan))
    fonts.unshift({
      name: sourceHan,
      label: '思源宋体',
      url: '/excerpt-card/' + sourceHan,
    });
  return fonts;
}

// Same portable reference as the native reader. Keep labels and URLs out of preferences.
export async function fontId(name: string) {
  return 'anxFont_' + (await digest(name, 'SHA-1')).slice(0, 12);
}

export function useFontAssets(enabled = true) {
  return useQuery({
    queryKey: ['assets', 'font'],
    queryFn: async () => {
      const { items } = await api.listAssets('font');
      const options = await Promise.all(
        readerFonts(items).map(async (font) => ({
          ...font,
          id: crypto.subtle ? await fontId(font.name) : '',
        })),
      );
      discardRemovedFonts(options);
      return { items, options };
    },
    enabled,
  });
}

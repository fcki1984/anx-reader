import { api } from '../api/client';
import { cloudFontUrl, fetchFont, fontId } from '../theme/fonts';

// Served by readerPaperPlugin from the same assets as the native sheet.
const sourceHan = '/excerpt-card/SourceHanSerifSC-Regular.otf';
export const templates = ['defaultTemplate', 'simpleTemplate', 'elegantTemplate', 'verticalTemplate'];
export const fields = [
  'excerptShareTemplate',
  'excerptShareFont',
  'excerptShareColorIndex',
  'excerptShareBgimgIndex',
];
export const bundled = 'anxFont_431a23c09480'; // FontModel.cssFamilyForFileName('SourceHanSerifSC-Regular.otf')
export const basicFonts = [
  { id: bundled, label: '思源宋体', url: sourceHan },
  { id: 'system', label: '系统字体', url: '' },
];

export async function cloudFonts() {
  const { items } = await api.listAssets('font');
  return Promise.all(
    items
      .filter((x) => x.name !== 'SourceHanSerifSC-Regular.otf')
      .map(async ({ name, sha256 }) => ({
        id: await fontId(name),
        label: name,
        url: cloudFontUrl(name, sha256),
      })),
  );
}

export function selectedFont(raw: unknown) {
  try {
    const name = JSON.parse(String(raw)).name;
    if (name === 'book' || name === 'system') return 'system';
    if (/^anxFont_[0-9a-f]{12}$/.test(name)) return String(name);
  } catch {
    /* unset */
  }
  return bundled;
}

export function fontWire(name: string) {
  return JSON.stringify(name === 'system' ? { label: name, name, path: name } : { name });
}

export async function cardImage(index: number) {
  if (index < 1 || index > 7) return;
  const image = new Image();
  image.src = '/excerpt-card/bg' + index + '.jpg';
  await image.decode();
  return image;
}

let nextFamily = 0;
// Use a unique face per sheet, even for equal filenames in different libraries.
// The caller removes it on selection change or close.
export async function cardFont(url: string, signal: AbortSignal) {
  if (!url) return;
  const response = await fetchFont(url, signal);
  if (!response.ok) throw Error();
  return new FontFace('AnxExcerpt' + ++nextFamily, await response.arrayBuffer()).load();
}

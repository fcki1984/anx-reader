import { webcrypto } from 'node:crypto';
import { act } from 'react';
import { createRoot, type Root } from 'react-dom/client';
import { QueryClient, QueryClientProvider } from '@tanstack/react-query';
import { afterEach, beforeEach, expect, it, vi } from 'vitest';
import { StyleControls } from '../reader/EpubStylePanel';
import { digest, syncableEdits, useEpubStyle } from '../reader/useEpubStyle';
import { toFoliateStylePayload } from '../reader/readerStyle';
import { READER_PALETTES, resolveThemeTokens, type AppPaletteId } from '../theme/readerPalette';

const theme = vi.hoisted(() => ({ paletteId: 'indigo' as AppPaletteId, isDark: false, trueDark: false, eInk: false }));
vi.mock('../theme/ThemeContext', () => ({
  useAnxTheme: () => ({ tokens: resolveThemeTokens(theme), prefs: theme, reduceMotion: theme.eInk }),
}));

const old = {
  type: 'assets', path: 'paper_amber.jpg', nightPath: 'paper_amber_night.jpg',
  selectedMode: 'night', opacity: 1, blur: 3, alignment: 'bottom',
};
const following = JSON.stringify({ paper: 'app', backgroundColor: 'FFEFF2FB', textColor: 'FF273957' });
const target = document.createElement('main');
let root: Root;
let client: QueryClient;
let style: ReturnType<typeof useEpubStyle>;
let values: Record<string, unknown>;
let writes: Record<string, unknown>[];
let images: { name: string; sha256: string }[];
let unexpected: string[];
let upload: Promise<void> | undefined;
const browser = () => {
  root = createRoot(target);
  client = new QueryClient({ defaultOptions: { queries: { retry: false } } });
};
const close = () => {
  act(() => root.unmount());
  client.clear();
};
const current = () => JSON.parse(String(values.bgimg));
const payload = () => toFoliateStylePayload(style.cfg, {
  ...resolveThemeTokens(theme), reduceMotion: theme.eInk, eInk: theme.eInk,
});
function Panel({ open }: { open: boolean }) {
  style = useEpubStyle();
  return open ? <StyleControls style={style} /> : null;
}
async function render(open = true) {
  await act(async () => root.render(<QueryClientProvider client={client}><Panel open={open} /></QueryClientProvider>));
  await until(() => style.loaded && !style.images.isPending && !style.fontLoading);
}
async function until(done: () => boolean) {
  for (let n = 0; n < 300; n++) {
    await act(async () => { await new Promise(resolve => setTimeout(resolve, 3)); });
    if (done()) return;
  }
  throw Error('Reader did not settle. ' + style.error + ' ' + JSON.stringify(values));
}
const button = (text: string) => Array.from(target.querySelectorAll('button')).find(b => b.getAttribute('aria-label') === text || b.textContent === text)!;
const select = (name: string) => target.querySelector<HTMLSelectElement>('select[aria-label="' + name + '"]')!;
async function edit(action: () => void) {
  const count = writes.length;
  await act(async () => action());
  await until(() => writes.length > count && client.isMutating() === 0);
}
const choose = (name: string, value: string) => edit(() => {
  const element = select(name);
  element.value = value;
  element.dispatchEvent(new Event('change', { bubbles: true }));
});

beforeEach(() => {
  Object.assign(theme, { paletteId: 'indigo', isDark: false, trueDark: false, eInk: false });
  values = { readTheme: following, autoAdjustReadingTheme: true, bgimg: JSON.stringify(old) };
  images = [];
  upload = undefined;
  unexpected = [];
  writes = [];
  vi.stubGlobal('crypto', webcrypto);
  vi.stubGlobal('IS_REACT_ACT_ENVIRONMENT', true);
  vi.stubGlobal('fetch', async (url: string, init?: RequestInit) => {
    if (url === '/api/assets/font') return Response.json({ items: [] });
    if (url === '/api/assets/bgimg' && init?.method === 'POST') {
      await upload;
      const item = { name: 'slow.jpg', sha256: 'v-new' };
      images = [...images, item];
      return Response.json(item);
    }
    if (url === '/api/assets/bgimg') return Response.json({ items: images });
    if (url === '/api/themes') return Response.json({ themes: [
      { themeKey: 'saved', backgroundColor: 'FFE1EBFF', textColor: 'FF232333' },
    ] });
    if (url === '/api/preferences/reading' && init?.method === 'PATCH') {
      const patch = JSON.parse(String(init.body));
      writes.push(patch);
      const { _readingBase, ...edits } = patch;
      values = { ...values, ...edits };
      return Response.json({ values, conflicts: [] });
    }
    if (url === '/api/preferences/values/reading') return Response.json({ values, conflicts: [] });
    unexpected.push(url);
    return new Response(null, { status: 404 });
  });
  document.body.appendChild(target);
  browser();
});
afterEach(() => {
  close();
  target.remove();
  vi.unstubAllGlobals();
  expect(unexpected).toEqual([]);
});

it('uses the appearance texture without overwriting an old image pair and restores it in a fresh browser', async () => {
  await render();
  expect(payload().backgroundImage).toContain('paper_amber.jpg');
  expect(writes).toEqual([]);
  expect(button('跟随外观').getAttribute('aria-pressed')).toBe('false');
  await edit(() => button('跟随外观').click());
  expect(payload()).toMatchObject({ bgimgBlur: 0, bgimgOpacity: 1, bgimgFit: 'cover' });
  expect(payload().backgroundImage).toContain('paper_indigo.jpg');
  expect(select('纸张背景').selectedOptions[0].disabled).toBe(true);
  expect(select('日夜用纸')).toBeNull();
  expect(current()).toEqual(old);
  expect(writes[0]).toEqual({ followReadingAppearance: true });
  expect(button('跟随外观').getAttribute('aria-pressed')).toBe('true');
  close();
  browser();
  theme.isDark = true;
  await render();
  expect(payload().backgroundImage).toContain('paper_indigo_night.jpg');
  expect(writes).toHaveLength(1);
  await edit(() => button('恢复上次背景').click());
  expect(current()).toEqual(old);
  expect(writes[1]).toEqual({ followReadingAppearance: false });
  expect(payload().backgroundImage).toContain('paper_amber_night.jpg');
  theme.isDark = false;
  await render();
  expect(payload().backgroundImage).toContain('paper_amber.jpg');
  expect(writes).toHaveLength(2);
});

it('uses the live application paper and ink in day, night, pure black and e-ink without persisting switches', async () => {
  values.bgimg = JSON.stringify({ ...old, enabled: false });
  for (const id of ['pine', 'indigo', 'clay', 'sea', 'violet', 'amber', '#214265'] as const) {
    theme.paletteId = id;
    for (const [isDark, trueDark, eInk] of [[false, false, false], [true, false, false], [true, true, false], [true, true, true]]) {
      Object.assign(theme, { isDark, trueDark, eInk });
      await render();
      const tokens = resolveThemeTokens(theme);
      expect(payload()).toMatchObject({
        backgroundColor: eInk ? '#FFFFFF' : trueDark ? '#000000' : tokens.paper,
        fontColor: tokens.ink,
        backgroundImage: trueDark || eInk || id.startsWith('#')
          ? 'none' : expect.stringContaining('paper_' + id + (isDark ? '_night' : '') + '.jpg'),
      });
      expect(style.cfg.customPaperColor ?? tokens.paper).toBe(tokens.paper);
      expect(style.cfg.customInkColor ?? tokens.ink).toBe(tokens.ink);
    }
  }
  expect(writes).toEqual([]);
});

it('turns the image off for an individual paper or ink edit and keeps the original pair after reset', async () => {
  await render();
  const setColor = (label: string, value: string) => edit(() => {
    const input = target.querySelector<HTMLInputElement>('input[aria-label="' + label + '"]')!;
    Object.getOwnPropertyDescriptor(HTMLInputElement.prototype, 'value')!.set!.call(input, value);
    input.dispatchEvent(new Event('input', { bubbles: true }));
  });
  await setColor('纸色', '#cceeff');
  expect(payload().backgroundImage).toBe('none');
  expect(JSON.parse(String(values.readTheme)).backgroundColor).toBe('FFCCEEFF');
  await edit(() => button('恢复上次背景').click());
  await setColor('墨色', '#181a20');
  expect(payload().backgroundImage).toBe('none');
  expect(JSON.parse(String(values.readTheme)).textColor).toBe('FF181A20');
  await edit(() => button('恢复上次背景').click());
  const saved = current();
  vi.stubGlobal('confirm', () => true);
  await edit(() => button('恢复默认排版').click());
  expect(payload()).toMatchObject({ backgroundColor: '#EFF2FB', backgroundImage: expect.stringContaining('paper_indigo.jpg') });
  expect(current()).toEqual(saved);
  await edit(() => button('恢复上次背景').click());
  expect(payload().backgroundImage).toContain(old.nightPath);
});

it('keeps fixed paper independent of night and e-ink, including after reloading cloud settings', async () => {
  await render();
  await edit(() => button('护眼米黄').click());
  expect(select('日夜用纸')).toBeNull();
  const fixed = { backgroundColor: '#F5ECD7', fontColor: '#433422', backgroundImage: 'none' };
  expect(payload()).toMatchObject(fixed);
  theme.isDark = true;
  theme.trueDark = true;
  await render();
  expect(payload()).toMatchObject(fixed);
  theme.eInk = true;
  await render();
  expect(payload()).toMatchObject({ backgroundColor: '#FFFFFF', fontColor: '#000000', backgroundImage: 'none' });
  theme.eInk = false;
  close();
  browser();
  await render();
  expect(payload()).toMatchObject(fixed);
  expect(writes).toHaveLength(1);
});

it('preserves a missing file pair while choosing plain paper before the asset list catches up', async () => {
  const uploaded = { ...old, type: 'localFile', path: await digest('day.jpg'), nightPath: await digest('night.jpg') };
  values.bgimg = JSON.stringify(uploaded);
  await render();
  await edit(() => button('跟随外观').click());
  expect(current()).toEqual(uploaded);
  images = [{ name: 'day.jpg', sha256: 'v-day' }, { name: 'night.jpg', sha256: 'v-night' }];
  await act(async () => { await style.images.refetch(); });
  await until(() => !!button('恢复上次背景'));
  expect(payload().backgroundImage).toContain('paper_indigo.jpg');
  await edit(() => button('恢复上次背景').click());
  expect(payload().backgroundImage).toContain('v-day');
  expect(current()).toEqual(uploaded);
});

it('does not reapply a late upload over a newer color after closing and reopening the panel', async () => {
  let release!: () => void;
  upload = new Promise<void>(resolve => { release = resolve; });
  await render();
  const input = target.querySelector<HTMLInputElement>('input[aria-label="上传背景"]')!;
  Object.defineProperty(input, 'files', { value: [new File(['test'], 'slow.jpg', { type: 'image/jpeg' })] });
  await act(async () => { input.dispatchEvent(new Event('change', { bubbles: true })); });
  await render(false);
  await render();
  await edit(() => button('护眼米黄').click());
  await act(async () => { release(); });
  await until(() => !!select('纸张背景').querySelector('option[value="slow.jpg"]'));
  expect(writes).toHaveLength(1);
  expect(payload()).toMatchObject({ backgroundColor: '#F5ECD7', backgroundImage: 'none' });
  expect(current()).toEqual({ ...old, enabled: false });
  await choose('纸张背景', 'slow.jpg');
  expect(current()).toMatchObject({ enabled: true, path: await digest('slow.jpg'), nightPath: null });
  expect(payload().backgroundImage).toContain('v-new');
});

it('identifies a legacy standalone night image in the selector and can hide and restore it', async () => {
  const image = { ...old, path: 'paper_clay_night.jpg', nightPath: null };
  values.bgimg = JSON.stringify(image);
  await render();
  expect(select('纸张背景').value).toBe('assets:paper_clay_night.jpg');
  await choose('纸张背景', '');
  expect(current()).toEqual({ ...image, enabled: false });
  await edit(() => button('恢复上次背景').click());
  expect(payload().backgroundImage).toContain('paper_clay_night.jpg');
});

it('keeps a separately selected manual night pair even when the app is light', async () => {
  values.autoAdjustReadingTheme = false;
  values.readTheme = JSON.stringify({ paper: 'clay', backgroundColor: 'FF2B1C19', textColor: 'FFFFEEDD' });
  await render();
  expect(payload()).toMatchObject({ backgroundColor: READER_PALETTES.clay.paperNight,
    fontColor: READER_PALETTES.clay.inkNight });
  expect(payload().backgroundImage).toContain('paper_amber_night.jpg');
  await choose('纸张背景', '');
  expect(current()).toEqual({ ...old, enabled: false });
  await choose('日夜用纸', 'day');
  expect(current()).toEqual({ ...old, selectedMode: 'day', enabled: false });
  expect(payload()).toMatchObject({ backgroundColor: READER_PALETTES.clay.paperDay, backgroundImage: 'none' });
  theme.isDark = true;
  await render();
  expect(payload().backgroundColor).toBe(READER_PALETTES.clay.paperDay);
  await choose('纸张背景', 'assets:paper_amber.jpg');
  expect(payload().backgroundImage).toContain('paper_amber.jpg');
});

it('keeps the previous uploaded pair and adjustments when choosing a saved color or explicitly hiding the image', async () => {
  const name = '纸 张.jpg';
  images = [{ name, sha256: 'v-day' }, { name: 'night.jpg', sha256: 'v-night' }];
  const uploaded = { ...old, type: 'localFile', path: await digest(name), nightPath: await digest('night.jpg'), opacity: .8 };
  values.bgimg = JSON.stringify(uploaded);
  await render();
  await until(() => style.cfg.bgimg === name);
  expect(payload().backgroundImage).toContain('v-day');
  expect(select('纸张背景').selectedOptions[0].textContent).toBe('日间 纸 张.jpg · 夜间 night.jpg');
  await edit(() => button('云端配色 · #E1EBFF').click());
  expect(payload()).toMatchObject({ backgroundColor: '#E1EBFF', fontColor: '#232333', backgroundImage: 'none' });
  expect(current()).toEqual({ ...uploaded, enabled: false });
  await choose('纸张背景', name);
  expect(current()).toEqual({ ...uploaded, enabled: true });
  expect(payload().backgroundImage).toContain('v-night');
  expect(select('纸张背景').selectedOptions[0].textContent).toBe('夜间 night.jpg · 日间 纸 张.jpg');
  await choose('纸张背景', '');
  expect(current()).toEqual({ ...uploaded, enabled: false });
  expect(JSON.stringify(writes)).not.toContain(name);
});

it('does not send a disputed image toggle when a style draft flushes', () => {
  expect(syncableEdits({ bgimgEnabled: false, bgimgBlur: 1, fontSize: 1.5 }, ['bgimg'])).toEqual({ fontSize: 1.5 });
});

it('uses appearance on a new library and keeps an explicit plain choice independent of the app', async () => {
  values = {};
  await render();
  expect(payload().backgroundImage).toContain('paper_indigo.jpg');
  expect(writes).toEqual([]);
  await choose('纸张背景', '');
  expect(button('跟随外观').getAttribute('aria-pressed')).toBe('false');
  theme.paletteId = 'sea';
  theme.isDark = true;
  await render();
  expect(payload()).toMatchObject({ backgroundColor: '#EFF2FB', fontColor: '#273957', backgroundImage: 'none' });
  await edit(() => button('跟随外观').click());
  expect(payload().backgroundImage).toContain('paper_sea_night.jpg');
  await edit(() => button('恢复手选纸张').click());
  expect(payload()).toMatchObject({ backgroundColor: '#EFF2FB', fontColor: '#273957', backgroundImage: 'none' });
});

it('restores a pinned manual palette across appearance changes and never writes colors when following', async () => {
  values = { readTheme: JSON.stringify({ paper: 'clay', textColor: 'FFE0D0C0', backgroundColor: 'FF221122' }),
    bgimg: JSON.stringify({ ...old, enabled: false }), autoAdjustReadingTheme: false };
  await render();
  expect(payload().backgroundColor).toBe(READER_PALETTES.clay.paperNight);
  await edit(() => button('跟随外观').click());
  expect(writes).toEqual([{ followReadingAppearance: true }]);
  close();
  browser();
  theme.paletteId = 'violet';
  await render();
  expect(payload().backgroundImage).toContain('paper_violet.jpg');
  await edit(() => button('恢复手选纸张').click());
  expect(writes[1]).toEqual({ followReadingAppearance: false });
  expect(payload()).toMatchObject({ backgroundColor: READER_PALETTES.clay.paperNight, backgroundImage: 'none' });
  expect(select('日夜用纸').value).toBe('night');
});

it('selects matched ink for a new manual texture and keeps the selected palette when the app changes', async () => {
  values = {};
  await render();
  await choose('纸张背景', 'assets:paper_amber.jpg');
  expect(payload().fontColor).toBe(READER_PALETTES.amber.inkDay);
  expect(button('跟随外观').getAttribute('aria-pressed')).toBe('false');
  theme.paletteId = 'sea';
  theme.isDark = true;
  await render();
  expect(payload()).toMatchObject({ fontColor: READER_PALETTES.amber.inkNight,
    backgroundImage: expect.stringContaining('paper_amber_night.jpg') });
  await choose('日夜用纸', 'day');
  expect(payload().fontColor).toBe(READER_PALETTES.amber.inkDay);
  expect(payload().backgroundImage).toContain('paper_amber.jpg');
  await choose('日夜用纸', 'auto');
  expect(payload().backgroundImage).toContain('paper_amber_night.jpg');
  await edit(() => button('护眼米黄').click());
  expect(payload().backgroundImage).toBe('none');
  await choose('纸张背景', 'assets:paper_amber.jpg');
  expect(payload()).toMatchObject({ fontColor: READER_PALETTES.amber.inkNight,
    backgroundImage: expect.stringContaining('paper_amber_night.jpg') });
});

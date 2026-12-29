import { act } from 'react';
import { createRoot } from 'react-dom/client';
import { QueryClient, QueryClientProvider } from '@tanstack/react-query';
import { expect, it, vi } from 'vitest';
import { StyleControls } from '../reader/EpubStylePanel';
import { DEFAULT_READER_STYLE } from '../reader/readerStyle';

const theme = vi.hoisted(() => ({
  prefs: { eInk: false },
  tokens: { paper: '#ffffff', ink: '#000000', isDark: false },
  reduceMotion: false,
}));
vi.mock('../theme/ThemeContext', () => ({ useAnxTheme: () => theme }));
vi.mock('../theme/sharedPreferences', () => ({ useSharedPreferences: () => ({ values: {} }) }));

it('explains the effective turn in settings while keeping the selected preference', async () => {
  vi.stubGlobal('IS_REACT_ACT_ENVIRONMENT', true);
  const target = document.createElement('main');
  const root = createRoot(target);
  const client = new QueryClient({ defaultOptions: { queries: { enabled: false } } });
  const cfg = { ...DEFAULT_READER_STYLE };
  const change = vi.fn();
  const style = { cfg, change, fontOptions: [], images: [], loaded: true } as unknown as
    Parameters<typeof StyleControls>[0]['style'];
  const render = () => act(async () => root.render(
    <QueryClientProvider client={client}><StyleControls style={style} /></QueryClientProvider>,
  ));
  const api = Object.getOwnPropertyDescriptor(document, 'startViewTransition');
  try {
    Object.defineProperty(document, 'startViewTransition', { value: undefined, configurable: true });
    await render();
    expect(target.textContent).not.toContain('不支持仿真');
    cfg.pageTurnStyle = 'curl';
    await render();
    expect(target.textContent).toContain('当前浏览器不支持仿真，已改用平移翻页');
    cfg.writingMode = 'vertical-rl';
    await render();
    expect(target.textContent).toContain('竖排阅读时使用平移翻页');
    theme.reduceMotion = true;
    await render();
    expect(target.textContent).toContain('已开启减少动态效果');
    theme.prefs.eInk = true;
    await render();
    expect(target.textContent).toContain('墨水屏模式下使用无动画翻页');
    expect(change).not.toHaveBeenCalled();
    const curl = Array.from(target.querySelectorAll('button')).find((button) => button.textContent === '仿真');
    expect(curl?.getAttribute('aria-pressed')).toBe('true');
  } finally {
    if (api) Object.defineProperty(document, 'startViewTransition', api);
    else Reflect.deleteProperty(document, 'startViewTransition');
    await act(async () => root.unmount());
    client.clear();
    vi.unstubAllGlobals();
  }
});

import React, { act } from 'react';
import { createRoot } from 'react-dom/client';
import { expect, it, vi } from 'vitest';
import { defaultInfo } from '../reader/readingPreferences';
import { ReadingInfoBars } from '../reader/ReadingInfo';

it('updates minute and battery without navigation, releases the listener, and omits unavailable battery', async () => {
  const battery = Object.assign(new EventTarget(), { level: 0.79 });
  const unsubscribe = vi.spyOn(battery, 'removeEventListener');
  const getBattery = vi.fn().mockResolvedValue(battery);
  const old = Object.getOwnPropertyDescriptor(navigator, 'getBattery');
  Object.defineProperty(navigator, 'getBattery', { configurable: true, value: getBattery });
  const host = document.createElement('div');
  const root = createRoot(host);
  vi.stubGlobal('IS_REACT_ACT_ENVIRONMENT', true);
  vi.useFakeTimers();
  vi.setSystemTime(new Date(2026, 11, 27, 21, 59, 59));
  const show = (key: string) =>
    root.render(
      <ReadingInfoBars
        key={key}
        info={defaultInfo}
        title="书名"
        location={{
          cfi: 'epubcfi(/6/2)',
          percentage: 0.2345,
          chapterCurrentPage: 2,
          chapterTotalPages: 3,
          chapterTitle: '第二章',
        }}
      />,
    );
  try {
    await act(async () => show('one'));
    expect(host.textContent).toContain('第二章');
    expect(host.textContent).toContain('2/3');
    expect(host.textContent).toContain('23.45%');
    expect(host.textContent).toContain('79%');
    expect(host.textContent).toContain('21:59');
    await act(async () => {
      vi.advanceTimersByTime(1100);
      battery.level = 0.8;
      battery.dispatchEvent(new Event('levelchange'));
    });
    expect(host.textContent).toContain('22:00');
    expect(host.textContent).toContain('80%');
    getBattery.mockRejectedValue(new Error('unavailable'));
    await act(async () => show('two'));
    expect(unsubscribe).toHaveBeenCalledOnce();
    expect(host.textContent).not.toContain('80%');
    expect(host.textContent).toContain('22:00');
  } finally {
    await act(async () => root.unmount());
    if (old) Object.defineProperty(navigator, 'getBattery', old);
    else Reflect.deleteProperty(navigator, 'getBattery');
    vi.useRealTimers();
    vi.unstubAllGlobals();
  }
});

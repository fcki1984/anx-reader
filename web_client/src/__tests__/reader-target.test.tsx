import { act, useState } from 'react';
import { createRoot } from 'react-dom/client';
import { MemoryRouter, useNavigate, useSearchParams, type NavigateFunction } from 'react-router-dom';
import { expect, it, vi } from 'vitest';
import { api } from '../api/client';
import { ReadingVisitContext, useOpeningTarget, useReadingSlot } from '../reader/readingVisit';
import { useReadingClock } from '../reader/useReadingClock';

it('consumes only a readable target on reconnect and honors the same URL on a new navigation', async () => {
  vi.stubGlobal('IS_REACT_ACT_ENVIRONMENT', true);
  vi.spyOn(api, 'recordReadingOpen').mockResolvedValue();
  const element = document.createElement('div');
  const root = createRoot(element);
  const url = '/read/book?cfi=page-3';
  const me = { deviceId: 'ref', deviceName: 'browser', platform: 'web', latestSeq: 1, libraryId: 'test', generation: '1' };
  let pause!: (value: boolean) => void;
  let loaded!: (value: boolean) => void;
  let go!: NavigateFunction;
  function Reader() {
    const [params] = useSearchParams();
    const [ready, setReady] = useState(false);
    loaded = setReady;
    useReadingClock('book', ready, () => {});
    return useOpeningTarget(params.get('cfi')) ?? 'cloud';
  }
  function Shell() {
    const [offline, setOffline] = useState(false);
    pause = setOffline;
    go = useNavigate();
    const slot = useReadingSlot(offline ? undefined : me, false);
    return <ReadingVisitContext.Provider value={slot}>{!offline && <Reader />}</ReadingVisitContext.Provider>;
  }
  const reconnect = async () => {
    await act(async () => pause(true));
    await act(async () => pause(false));
  };
  try {
    await act(async () => root.render(<MemoryRouter initialEntries={[url]}><Shell /></MemoryRouter>));
    await reconnect();
    expect(element.textContent).toBe('page-3');
    await act(async () => loaded(true));
    await act(async () => loaded(false));
    expect(element.textContent).toBe('page-3');
    await reconnect();
    expect(element.textContent).toBe('cloud');
    await act(async () => go(url));
    expect(element.textContent).toBe('page-3');
  } finally {
    await act(async () => root.unmount());
    vi.restoreAllMocks();
    vi.unstubAllGlobals();
  }
});

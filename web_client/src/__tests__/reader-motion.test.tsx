import { act } from 'react';
import { createRoot } from 'react-dom/client';
import { QueryClient, QueryClientProvider } from '@tanstack/react-query';
import { afterEach, expect, it, vi } from 'vitest';
import { passageMessages } from '../api/threads';
import { api, outbox } from '../api/client';
import { outboxEvent, type Pending } from '../api/readingOutbox';
import { Notifications, notify } from '../components/Notifications';
import { ReadingSyncStatus, ReadingAlert } from '../components/ReadingSyncStatus';
import type { CloudNote } from '../api/types';
import { MessageInput } from '../components/MessageInput';
import { TocPanel } from '../pages/ReaderPage';
import { ReferenceDialog } from '../reader/ReferenceDialog';
import { ThoughtThreadPanel } from '../reader/ThoughtThreadPanel';
import { useReaderBack } from '../reader/useReaderBack';
import { useReaderOverlay, useSpeechBar } from '../reader/useReaderOverlay';
import { ReaderRoutes } from '../reader/ReaderRoutes';
import { useReadingClock } from '../reader/useReadingClock';
import { MemoryRouter, Route, useLocation, useNavigate } from 'react-router-dom';

vi.mock('../theme/ThemeContext', () => ({
  useAnxTheme: () => ({ reduceMotion: false, prefs: { openBookAnimation: true }, tokens: { isDark: false } }),
}));

function mount() {
  vi.stubGlobal('IS_REACT_ACT_ENVIRONMENT', true);
  const target = document.createElement('main');
  document.body.append(target);
  const root = createRoot(target);
  const button = (text: string) =>
    Array.from(target.querySelectorAll('button')).find((el) => el.textContent === text)!;
  return { target, button, root };
}

afterEach(() => {
  document.body.replaceChildren();
  vi.useRealTimers();
  vi.unstubAllGlobals();
  vi.restoreAllMocks();
  localStorage.clear();
});

it('mounts only the nearby chapters and reopens at the current chapter after visiting bookmarks', async () => {
  const { root, button, target } = mount();
  const toc = Array.from({ length: 3000 }, (_, i) => ({
    level: 0,
    label: '第' + i + '章',
    href: 'text#' + i,
  }));
  const jump = vi.fn();
  try {
    await act(async () =>
      root.render(
        <TocPanel
          toc={toc}
          currentHref="text#2300"
          bookmarks={[]}
          onClose={vi.fn()}
          onJumpHref={jump}
          onJumpCfi={vi.fn()}
        />,
      ),
    );
    expect(target.querySelectorAll('button').length).toBeLessThan(130);
    expect(target.querySelector('[aria-current]')?.textContent).toBe('第2300章');
    await act(async () => button('书签 (0)').click());
    await act(async () => button('目录 (3000)').click());
    await act(async () => button('第2300章').click());
    expect(jump).toHaveBeenCalledWith('text#2300');
    expect(target.textContent).not.toContain('第2999章');
    const nested = [{ label: '卷一', href: '', level: 0, subitems: [toc[2300]] }];
    await act(async () =>
      root.render(
        <TocPanel
          toc={nested}
          currentHref="text#2300"
          bookmarks={[]}
          onClose={vi.fn()}
          onJumpHref={jump}
          onJumpCfi={vi.fn()}
        />,
      ),
    );
    await act(async () => button('卷一').click());
    expect(target.querySelector('[aria-current]')?.textContent).toBe('卷一');
    await act(async () => button('卷一').click());
    expect(target.querySelector('[aria-current]')?.textContent).toBe('第2300章');
  } finally {
    await act(async () => root.unmount());
  }
});

it('keeps the page shield through drawer exit, and never leaves it on the wide split layout', async () => {
  vi.useFakeTimers();
  vi.stubGlobal('innerWidth', 390);
  const { root, target } = mount();
  const close = vi.fn();
  function Reader({ panel }: { panel: 'toc' | 'none' | 'thought' }) {
    const layer = useReaderOverlay(panel, 840, true, close);
    return (
      <>
        <div inert={layer.active} data-page />
        {layer.backdrop}
        {layer.panel !== 'none' && <aside {...layer.props}>{layer.panel}</aside>}
      </>
    );
  }
  const render = async (panel: 'toc' | 'none' | 'thought') =>
    act(async () => root.render(<Reader panel={panel} />));
  try {
    await render('toc');
    const shade = target.querySelector<HTMLElement>('.anx-reader-backdrop')!;
    await act(async () => shade.dispatchEvent(new Event('pointercancel', { bubbles: true })));
    expect(close).not.toHaveBeenCalled();
    await act(async () => shade.click());
    expect(close).toHaveBeenCalledTimes(1);
    await render('none');
    expect(target.querySelector('[data-page]')?.hasAttribute('inert')).toBe(true);
    expect(target.querySelector('aside')?.dataset.closing).toBe('true');
    await render('thought');
    await act(async () => {
      vi.advanceTimersByTime(250);
    });
    expect(target.querySelector('aside')?.dataset.readerOverlay).toBe('sheet');
    await render('none');
    await act(async () => {
      vi.advanceTimersByTime(250);
    });
    expect(target.querySelector('.anx-reader-backdrop, [inert], aside')).toBeNull();
    vi.stubGlobal('innerWidth', 1100);
    await act(async () => {
      window.dispatchEvent(new Event('resize'));
    });
    await render('toc');
    expect(target.querySelector('aside')?.textContent).toBe('toc');
    expect(target.querySelector('.anx-reader-backdrop, [inert]')).toBeNull();
  } finally {
    await act(async () => root.unmount());
  }
});

it.each(['touchend', 'touchcancel'])(
  'keeps a held touch off the book until %s, even after the fade',
  async (end) => {
    vi.useFakeTimers();
    vi.stubGlobal('innerWidth', 390);
    const { root, target } = mount();
    function Reader({ open }: { open: boolean }) {
      const layer = useReaderOverlay(open ? 'toc' : 'none', 840, true, vi.fn());
      return (
        <>
          <div inert={layer.active} data-page />
          {layer.backdrop}
        </>
      );
    }
    try {
      await act(async () => root.render(<Reader open />));
      const shade = target.querySelector<HTMLElement>('.anx-reader-backdrop')!;
      shade.dispatchEvent(new Event('touchstart', { bubbles: true }));
      // A scroll can cancel pointer events before the user lifts their finger.
      shade.dispatchEvent(new Event('pointercancel', { bubbles: true }));
      await act(async () => root.render(<Reader open={false} />));
      await act(async () => {
        vi.advanceTimersByTime(600);
      });
      expect(shade.isConnected).toBe(true);
      expect(target.querySelector('[data-page]')?.hasAttribute('inert')).toBe(true);
      const release = new Event(end, { bubbles: true, cancelable: end === 'touchend' });
      await act(async () => {
        shade.dispatchEvent(release);
      });
      expect(release.defaultPrevented).toBe(end === 'touchend');
      expect(target.querySelector('.anx-reader-backdrop, [inert]')).toBeNull();
    } finally {
      await act(async () => root.unmount());
    }
  },
);

it('keeps the reference TOC modal over both books until the Back touch ends', async () => {
  const { root, target } = mount();
  const close = vi.fn();
  const proto = HTMLDialogElement.prototype;
  const previous = [proto.showModal, proto.close];
  proto.showModal = proto.close = vi.fn();
  try {
    await act(async () =>
      root.render(
        <ReferenceDialog title="参考目录" guardReaderTouch onClose={close}>
          章节
        </ReferenceDialog>,
      ),
    );
    const dialog = target.querySelector('dialog')!;
    dialog.dispatchEvent(new Event('touchstart', { bubbles: true }));
    const cancel = new Event('cancel', { cancelable: true });
    dialog.dispatchEvent(cancel);
    expect(cancel.defaultPrevented).toBe(true);
    expect(close).not.toHaveBeenCalled();
    const release = new Event('touchend', { cancelable: true, bubbles: true });
    dialog.dispatchEvent(release);
    expect(release.defaultPrevented).toBe(true);
    expect(close).toHaveBeenCalledOnce();
  } finally {
    await act(async () => root.unmount());
    [proto.showModal, proto.close] = previous;
  }
});

it('resizes only the sheet and consumes the first Back for a visible keyboard', async () => {
  const { root, target } = mount();
  const keyboard = Object.assign(new EventTarget(), { height: 371, offsetTop: 16, scale: 1 });
  vi.stubGlobal('visualViewport', keyboard);
  vi.stubGlobal('innerHeight', 800);
  const close = vi.fn();
  function Reader() {
    useReaderBack(close);
    return (
      <div id="root">
        <div className="h-dvh">
          <aside data-reader-overlay="sheet">
            <MessageInput value={'尚未发送\n第二行'} onChange={vi.fn()} />
          </aside>
        </div>
      </div>
    );
  }
  try {
    await act(async () => root.render(<Reader />));
    const input = target.querySelector('textarea')!,
      sheet = target.querySelector('aside')!;
    await act(async () => input.focus());
    expect(sheet.style.getPropertyValue('--anx-keyboard-height')).toBe('371px');
    expect(sheet.style.getPropertyValue('--anx-keyboard-top')).toBe('16px');
    expect(sheet.parentElement?.dataset.keyboard).toBeUndefined();
    const back = () =>
      act(async () => {
        window.dispatchEvent(new KeyboardEvent('keydown', { key: 'Escape' }));
      });
    await back();
    expect(close).not.toHaveBeenCalled();
    expect(input.value).toBe('尚未发送\n第二行');
    expect(sheet.dataset.keyboard).toBeUndefined();
    await back();
    expect(close).toHaveBeenCalledOnce();
  } finally {
    await act(async () => root.unmount());
    history.replaceState(null, '', '/');
  }
});

const note = (id: string, replyTo?: string) =>
  ({
    noteKey: 'key-' + id,
    thoughtId: id,
    replyTo,
    cfi: 'anchor',
    bookKey: 'book',
    isThought: true,
    isAiThought: id === '2',
    readerNote: '想法内容' + id,
    updateTimeIso: '2026-01-01T10:00:0' + id + 'Z',
  }) as CloudNote;

it('uses creation time across old reply links, preserving microseconds and edits', () => {
  const first = { ...note('6'), createTimeIso: '2026-01-01T10:00:01.000001Z' };
  const last = { ...note('1', '6'), createTimeIso: '2026-01-01T10:00:01.000002Z' };
  expect(passageMessages([last, first], 'book', 'anchor')).toEqual([first, last]);
});

it('uses legacy precedences only within the same instant, despite reversed IDs and later edits', () => {
  const tie = { createTimeIso: '2025-03-02T00:00:00.000001Z' };
  const question = { ...note('9'), ...tie };
  const answer = { ...note('2', '9'), ...tie };
  const followup = { ...note('1', '2'), ...tie };
  const before = { ...note('8', '9'), createTimeIso: '2025-03-02T00:00:00.000000Z' };
  const after = { ...note('0'), createTimeIso: '2025-03-02T00:00:00.000002Z' };
  const input = [after, followup, answer, before, question];
  const ordered = [before, question, answer, followup, after];
  expect(passageMessages(input, 'book', 'anchor')).toEqual(ordered);
  expect(passageMessages(input.reverse(), 'book', 'anchor')).toEqual(ordered);
  const old = { ...question, createTimeIso: '2025-03-02' };
  const midnight = { ...answer, createTimeIso: '2025-03-02T00:00:00Z' };
  expect(passageMessages([midnight, old], 'book', 'anchor')).toEqual([old, midnight]);
});

it('focuses a legacy message without folding, threading or quoting its parent', async () => {
  const { root, button, target } = mount();
  const client = new QueryClient();
  const done = async () => {};
  try {
    await act(async () =>
      root.render(
        <QueryClientProvider client={client}>
          <ThoughtThreadPanel
            bookKey="book"
            version="v1"
            anchorCfi="anchor"
            anchorQuote="选文"
            chapterTitle="第一章"
            focusNoteKey="key-2"
            notes={[note('1'), note('2', '1'), note('3', '2'), note('4')]}
            onClose={vi.fn()}
            onJumpToCfi={vi.fn()}
            onUpdateThought={done}
            onDeleteThought={done}
            onResolveConflict={done}
          />
        </QueryClientProvider>,
      ),
    );
    expect(target.querySelector('form')?.textContent).not.toContain('想法内容2');
    expect(document.activeElement?.getAttribute('data-thread-note')).toBe('key-2');
    expect(target.querySelector('[data-selected]')?.getAttribute('data-thread-note')).toBe('key-2');
    expect([...target.querySelectorAll('[data-thread-note]')].map(n => n.getAttribute('data-thread-note')))
      .toEqual(['key-1', 'key-2', 'key-3', 'key-4']);
    expect(target.textContent).not.toMatch(/楼|回复|收起|展开/);
  } finally {
    await act(async () => root.unmount());
    client.clear();
  }
});

it('drags only the sheet heading, snaps back on cancellation and ignores controls and a second finger', async () => {
  vi.stubGlobal('innerWidth', 390);
  const { root, target } = mount();
  const close = vi.fn();
  function Sheet() {
    const layer = useReaderOverlay('thought', 840, true, close);
    return (
      <>
        {layer.backdrop}
        <aside {...layer.props}>
          <header data-reader-grip>
            <span>标题</span>
            <button>关闭</button>
          </header>
          <main>正文</main>
        </aside>
      </>
    );
  }
  try {
    await act(async () => root.render(<Sheet />));
    const sheet = target.querySelector('aside')!;
    Object.defineProperty(sheet, 'offsetHeight', { value: 400 });
    Object.assign(sheet, {
      setPointerCapture: vi.fn(),
      hasPointerCapture: () => true,
      releasePointerCapture: vi.fn(),
    });
    const emit = (type: string, y: number, selector = 'span', id = 2, x = 100, pointerType = 'touch') => {
      const event = Object.assign(new MouseEvent(type, { bubbles: true, clientX: x, clientY: y }), {
        pointerType,
        pointerId: id,
        isPrimary: id === 2,
      });
      sheet.querySelector(selector)!.dispatchEvent(event);
    };
    for (const selector of ['main', 'button']) {
      emit('pointerdown', 10, selector);
      emit('pointermove', 140, selector);
      emit('pointerup', 140, selector);
    }
    emit('pointerdown', 10, 'span', 2, 5);
    emit('pointermove', 170);
    emit('pointerup', 170);
    emit('pointerdown', 10, 'span', 2, 100, 'mouse');
    emit('pointermove', 170);
    emit('pointerup', 170);
    emit('pointerdown', 10);
    emit('pointermove', 20, 'span', 2, 170);
    emit('pointermove', 170);
    emit('pointerup', 170);
    expect(close).not.toHaveBeenCalled();
    for (const end of ['pointercancel', 'lostpointercapture', 'another', 'short', 'blur', 'resize']) {
      emit('pointerdown', 12);
      emit('pointermove', 128);
      expect(sheet.style.getPropertyValue('--anx-sheet-drag')).toBe('116px');
      if (end === 'another') emit('pointerdown', 135, 'span', 3);
      else if (end === 'blur' || end === 'resize')
        await act(async () => {
          window.dispatchEvent(new Event(end));
        });
      else if (end === 'short') {
        emit('pointermove', 34);
        emit('pointerup', 34);
      } else emit(end, 128);
      expect(sheet.hasAttribute('data-dragging')).toBe(false);
      expect(close).not.toHaveBeenCalled();
    }
    emit('pointerdown', 12);
    emit('pointermove', 152);
    emit('pointerup', 152);
    expect(close).toHaveBeenCalledOnce();
  } finally {
    await act(async () => root.unmount());
  }
});

it('reverses a closing speech bar on reopen and removes it immediately at desktop width', async () => {
  vi.useFakeTimers();
  vi.stubGlobal('innerWidth', 390);
  const { root, target } = mount();
  function Speech({ open }: { open: boolean }) {
    return useSpeechBar(open, 840) ? <div data-bar /> : null;
  }
  const render = async (open: boolean) => act(async () => root.render(<Speech open={open} />));
  try {
    await render(true);
    await render(false);
    expect(target.querySelector('[data-bar]')).toBeTruthy();
    await render(true);
    await act(async () => {
      vi.advanceTimersByTime(270);
    });
    expect(target.querySelector('[data-bar]')).toBeTruthy();
    await render(false);
    await act(async () => {
      vi.advanceTimersByTime(270);
    });
    expect(target.querySelector('[data-bar]')).toBeNull();
    vi.stubGlobal('innerWidth', 1180);
    await render(true);
    await render(false);
    expect(target.querySelector('[data-bar]')).toBeNull();
  } finally {
    await act(async () => root.unmount());
  }
});

it('retains the outgoing dark paper until the returned shelf is ready', async () => {
  vi.stubGlobal('innerWidth', 390);
  vi.useFakeTimers();
  const { root, button, target } = mount();
  function Reader() {
    const navigate = useNavigate();
    return (
      <button data-reader-paper="#101317" onClick={() => navigate(-1)}>
        返回书架
      </button>
    );
  }
  try {
    await act(async () =>
      root.render(
        <MemoryRouter initialEntries={['/', '/read/sample']}>
          <ReaderRoutes>
            <Route path="/read/:id" element={<Reader />} />
            <Route
              path="/"
              element={
                <section className="anx-home">
                  <div data-return-loading />
                </section>
              }
            />
          </ReaderRoutes>
        </MemoryRouter>,
      ),
    );
    await act(async () => button('返回书架').click());
    const host = target.querySelector<HTMLElement>('[data-reader-return]')!;
    expect(host.style.backgroundColor).toBe('rgb(16, 19, 23)');
    await act(async () => {
      vi.advanceTimersByTime(1200);
    });
    expect(host.dataset.readerReturn).toBe('fade');
    await act(async () =>
      host.querySelector('[data-return-loading]')!.removeAttribute('data-return-loading'),
    );
    await act(async () => {
      vi.advanceTimersByTime(400);
    });
    expect(host.style.backgroundColor).toBe('');
    expect(host.hasAttribute('data-reader-return')).toBe(false);
  } finally {
    await act(async () => root.unmount());
  }
});

it('pauses the mounted reader while configuring a service, then resumes without a second visit', async () => {
  vi.useFakeTimers();
  vi.setSystemTime(new Date(2026, 2, 1, 12));
  vi.spyOn(document, 'hasFocus').mockReturnValue(true);
  const { root, button, target } = mount();
  const dialog = HTMLDialogElement.prototype;
  const previous = [dialog.showModal, dialog.close];
  dialog.showModal = dialog.close = vi.fn();
  const time = vi.spyOn(api, 'addReadingTime').mockResolvedValue(undefined);
  const open = vi.spyOn(api, 'recordReadingOpen').mockResolvedValue(undefined);
  const flush = vi.fn();
  const narration = { current: true };
  let turn!: () => void;
  function Reader() {
    const navigate = useNavigate();
    const location = useLocation();
    turn = useReadingClock('book', true, flush, narration);
    return <button onClick={() => navigate('/settings', { state: { chatReturn: location.key } })}>去设置</button>;
  }
  function Settings() {
    const navigate = useNavigate();
    return <button onClick={() => navigate(-1)}>返回阅读</button>;
  }
  try {
    await act(async () => root.render(
      <MemoryRouter initialEntries={['/read/book']}>
        <ReaderRoutes chatSettings={<Settings />}>
          <Route path="/read/:id" element={<Reader />} />
        </ReaderRoutes>
      </MemoryRouter>,
    ));
    vi.advanceTimersByTime(6200);
    const original = button('去设置');
    await act(async () => original.click());
    expect(target.querySelector('dialog')).toBeTruthy();
    expect(flush).toHaveBeenCalledOnce();
    expect(time.mock.calls.map(([, body]) => body.deltaSeconds)).toEqual([6]);
    for (let i = 0; i < 6; i++) {
      for (const name of ['pointerdown', 'wheel', 'keydown', 'focus', 'pageshow'])
        window.dispatchEvent(new Event(name));
      turn();
      vi.advanceTimersByTime(40000);
    }
    expect(time).toHaveBeenCalledOnce();
    await act(async () => button('返回阅读').click());
    expect(button('去设置')).toBe(original);
    expect(open).toHaveBeenCalledOnce();
    vi.advanceTimersByTime(5300);
    window.dispatchEvent(new Event('pagehide'));
    expect(time.mock.calls.map(([, body]) => body.deltaSeconds)).toEqual([6, 5]);
    expect(flush).toHaveBeenCalledTimes(2);
  } finally {
    await act(async () => root.unmount());
    [dialog.showModal, dialog.close] = previous;
  }
});

function queueView() {
  vi.useFakeTimers();
  const { target, button, root } = mount();
  const client = new QueryClient();
  const progress: Pending = {
    id: 'a',
    key: 'md5:private-technical-id',
    kind: 'progress',
    created: 1,
    body: { lastReadPosition: 'here', readingPercentage: 0.38 },
  };
  const time: Pending = { ...progress, id: 'b', kind: 'reading-time', body: { deltaSeconds: 30 } };
  const pending = vi.spyOn(outbox, 'pending').mockReturnValue([progress, time]);
  const invalidate = vi.spyOn(client, 'invalidateQueries');
  const dialog = HTMLDialogElement.prototype;
  const previous = [dialog.showModal, dialog.close];
  dialog.showModal = dialog.close = vi.fn();
  const update = (kind: string) =>
    act(async () => {
      window.dispatchEvent(new CustomEvent(outboxEvent, { detail: kind }));
      vi.advanceTimersByTime(60);
    });
  const render = (reading: boolean, connected = true) =>
    act(async () =>
      root.render(
        <QueryClientProvider client={client}>
          <Notifications key={String(reading)} />
          <ReadingSyncStatus reading={reading} connected={connected}>
            <ReadingAlert home={!reading} />
          </ReadingSyncStatus>
        </QueryClientProvider>,
      ),
    );
  const close = async () => {
    await act(async () => root.unmount());
    [dialog.showModal, dialog.close] = previous;
    client.clear();
  };
  const icon = () => target.querySelector<HTMLButtonElement>('[data-reading-alert]');
  const tick = (ms: number) =>
    act(async () => {
      vi.advanceTimersByTime(ms);
    });
  return { target, button, progress, time, pending, invalidate, render, icon, update, tick, close };
}

it('shows only live position choices without offering an offline retry', async () => {
  const { target, button, progress, time, pending, invalidate, render, icon, update, close } =
    queueView();
  try {
    await render(true);
    await update('reading-time');
    // A queue change is not a time receipt. Only a confirmed total should
    // refresh statistics. It patches the matching cached book in place.
    expect(invalidate).not.toHaveBeenCalled();
    expect(icon()).toBeNull();
    pending.mockReturnValue([progress, time, { ...time, kind: 'notes', id: 'c' }]);
    await update('notes');
    expect(target.textContent).toBe('');
    pending.mockReturnValue([
      {
        ...progress,
        conflict: { title: '山海来信', lastReadPosition: 'x', readingPercentage: 0.45, progressHlc: 'new' },
      },
    ]);
    await update('progress');
    expect(icon()?.dataset.readingAlert).toBe('warning');
    expect(target.textContent).toBe('');
    await act(async () => icon()!.click());
    expect(target.textContent).toContain('山海来信');
    expect(target.textContent).not.toContain('md5:');
    expect(target.textContent).toContain('使用当前页面位置（38%）');
    expect(target.textContent).toContain('使用云端位置（45%）');
    expect(target.textContent).not.toContain('立即重试');
    pending.mockReturnValue([...outbox.pending(), time]);
    await update('reading-time');
    expect(target.textContent).not.toContain('立即重试');
    expect(target.textContent).not.toContain('自动提交');
    await act(async () => target.querySelector<HTMLButtonElement>('[aria-label="关闭同步详情"]')!.click());
    expect(target.textContent).toBe('');
  } finally {
    await close();
  }
});

it('only notifies once after leaving when disconnected, skips normal connection delays and recovered exits', async () => {
  const { target, render, icon, tick, update, close } = queueView();
  try {
    await render(true, false);
    await tick(4999);
    expect(icon()).toBeNull();
    await tick(1);
    expect(icon()?.dataset.readingAlert).toBe('warning');
    expect(target.textContent).toBe('');
    await render(false, true);
    await tick(500);
    expect(target.textContent).toBe('已连接');
    expect(icon()?.dataset.readingAlert).toBe('online');
    await render(true, false);
    await tick(5000);
    await render(false, false);
    await tick(349);
    expect(target.textContent).toBe('已断开');
    await tick(1);
    expect(target.textContent).toContain('正在重新连接云端');
    expect(target.querySelectorAll('[role="status"]')).toHaveLength(1);
    await tick(4000);
    await update('progress');
    expect(target.textContent).toBe('已断开');
    expect(icon()?.dataset.readingAlert).toBe('warning');
  } finally {
    await close();
  }
});

it('does not claim the cloud is connected just because the browser regained network access', async () => {
  const { target, render, icon, tick, close } = queueView();
  const network = vi.spyOn(window.navigator, 'onLine', 'get').mockReturnValue(false);
  try {
    await render(true, false);
    await tick(5100);
    expect(icon()?.dataset.readingAlert).toBe('warning');
    network.mockReturnValue(true);
    await act(async () => {
      window.dispatchEvent(new Event('online'));
    });
    await tick(250);
    expect(icon()?.dataset.readingAlert).toBe('warning');
    expect(target.textContent).toBe('');
    await render(true, true);
    expect(icon()).toBeNull();
    await render(false, true);
    await tick(400);
    expect(icon()?.dataset.readingAlert).toBe('online');
    expect(target.textContent).toBe('已连接');
  } finally {
    network.mockRestore();
    await close();
  }
});

it('shows a live undo window without claiming that the edit or a failed write was saved', async () => {
  const { target, button, progress, pending, render, icon, tick, update, close } = queueView();
  const discard = vi.spyOn(outbox, 'discard').mockReturnValue(undefined);
  try {
    await render(true);
    pending.mockReturnValue([{ ...progress, kind: 'delete', notBefore: Date.now() + 10000 }]);
    await update('delete');
    expect(target.textContent).toContain('即将删除想法');
    await act(async () => button('撤销 (10 秒)').click());
    expect(discard).toHaveBeenCalledWith(progress.id);
    pending.mockReturnValue([]);
    await update('storage');
    expect(target.textContent).toBe('');
    expect(icon()?.dataset.readingAlert).toBe('warning');
    await render(false);
    await tick(350);
    expect(target.textContent).toContain('云端未确认修改');
    await act(async () => button('查看详情').click());
    expect(target.textContent).toContain('请先核对最新记录');
    expect(target.textContent).not.toContain('已留在此浏览器');
    await act(async () => button('已了解').click());
    expect(icon()?.dataset.readingAlert).toBe('online');
  } finally {
    await close();
  }
});

it('replaces a transient result without shifting focus or hiding the new message too early', async () => {
  vi.useFakeTimers();
  const { root, target } = mount();
  try {
    await act(async () =>
      root.render(
        <>
          <textarea />
          <Notifications />
        </>,
      ),
    );
    const input = target.querySelector('textarea')!;
    input.focus();
    await act(async () => {
      notify('已导出笔记');
    });
    await act(async () => {
      vi.advanceTimersByTime(3000);
    });
    await act(async () => {
      notify('已复制内容');
    });
    await act(async () => {
      vi.advanceTimersByTime(1001);
    });
    expect(target.querySelectorAll('[role=status]')).toHaveLength(1);
    expect(target.querySelector('[role=status]')?.textContent).toBe('已复制内容');
    expect(document.activeElement).toBe(input);
    await act(async () => {
      vi.advanceTimersByTime(2999);
    });
    expect(target.querySelector('[role=status]')).toBeNull();
    expect(document.activeElement).toBe(input);
  } finally {
    await act(async () => root.unmount());
  }
});

it('keeps thought actions recoverable in the reader when deleting or resolving fails', async () => {
  const { root, button, target } = mount();
  const client = new QueryClient();
  const record = {
    ...note('1'),
    hasConflict: true,
    serverSeq: 3,
    conflictHeads: ['first', 'second'].map((nodeId, i) => ({
      nodeId,
      hlc: String(i),
      wallTimeMs: i,
      text: nodeId,
    })),
  };
  const failed = async () => {
    throw Error('offline');
  };
  try {
    await act(async () =>
      root.render(
        <QueryClientProvider client={client}>
          <ThoughtThreadPanel
            bookKey="book"
            version="v1"
            anchorCfi="anchor"
            anchorQuote="选文"
            chapterTitle="第一章"
            notes={[record, note('2')]}
            onClose={vi.fn()}
            onJumpToCfi={vi.fn()}
            onUpdateThought={failed}
            onDeleteThought={failed}
            onResolveConflict={failed}
          />
        </QueryClientProvider>,
      ),
    );
    expect(target.querySelector('[data-thread-note="key-1"] button[aria-expanded]')).toBeNull();
    await act(async () => target.querySelector<HTMLButtonElement>('[data-thread-note="key-2"] button[aria-expanded]')!.click());
    await act(async () => button('删除').click());
    await act(async () => button('删除').click());
    expect(target.textContent).toContain('未能删除想法');
    await act(async () => button('采用此版').click());
    expect(target.textContent).toContain('未能处理冲突');
    expect(target.textContent).toContain('想法内容1');
    expect(target.textContent).toContain('second');
  } finally {
    await act(async () => root.unmount());
    client.clear();
  }
});

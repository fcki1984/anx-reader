import { act } from 'react';
import { createRoot, type Root } from 'react-dom/client';
import { afterEach, beforeEach, expect, it, vi } from 'vitest';
import { reportConnectionLoss, resumeCloud } from '../api/cloudConnection';
import { Notifications, notify } from '../components/Notifications';
import { useNativeReader } from '../reader/nativeReader';
import { ReadingPausedContext } from '../reader/useReadingClock';

const host = vi.hoisted(() => ({ active: false, send: vi.fn() }));
const alert = vi.hoisted(() => ({ problem: '', open: false, show: vi.fn() }));
vi.mock('../nativeHost', () => ({ nativeReaderState: host.send, useNativeHost: () => host.active }));
vi.mock('../components/ReadingSyncStatus', () => ({ useReadingAlert: () => alert }));
vi.mock('../theme/ThemeContext', () => ({
  useAnxTheme: () => ({ tokens: { onSurface: '#112233', surfaceContainer: '#eeeeee' } }),
}));

const activity = vi.fn(), leave = vi.fn(), history = vi.fn(), prev = vi.fn(), next = vi.fn();
const search = vi.fn(), seek = vi.fn();
type Controls = Parameters<typeof useNativeReader>[0];
const base: Controls = {
  format: 'epub', title: 'Book', subtitle: 'Chapter',
  visible: true, busy: false, progress: .5, page: 2, pages: 6,
  canBack: true, canForward: false, active: [], webLayer: false,
  tools: { search }, activity, leave, history, prev, next, seek,
};
let root: Root;
const target = document.createElement('main');
let onDrafts: ReturnType<typeof useNativeReader>['onDrafts'];
function Reader(props: Controls) {
  const view = useNativeReader(props);
  onDrafts = view.onDrafts;
  return view.native ? null : <header>Web tools</header>;
}
function render(changes: Partial<Controls> = {}, paused = false) {
  act(() => root.render(
    <ReadingPausedContext.Provider value={paused}>
      <Notifications />
      <Reader {...base} {...changes} />
    </ReadingPausedContext.Provider>,
  ));
}
function send(action: string, value?: unknown) {
  act(() => { window.dispatchEvent(new CustomEvent('anx:native-reader-action', { detail: { action, value } })); });
}
const last = () => host.send.mock.calls.at(-1)?.[0];
beforeEach(() => {
  vi.stubGlobal('IS_REACT_ACT_ENVIRONMENT', true);
  vi.clearAllMocks();
  host.active = true;
  alert.open = false;
  alert.problem = '';
  root = createRoot(target);
});
afterEach(() => {
  act(() => root.unmount());
  resumeCloud();
  vi.unstubAllGlobals();
});

it('keeps Web controls until handshake and sends only the display fields, once per change', () => {
  host.active = false;
  render();
  expect(target.querySelector('header')).toBeTruthy();
  send('next');
  expect(next).not.toHaveBeenCalled();
  expect(host.send).not.toHaveBeenCalled();
  host.active = true;
  render();
  expect(target.querySelector('header')).toBeNull();
  expect(last()).toEqual({
    format: 'epub', title: 'Book', subtitle: 'Chapter', visible: true, busy: false,
    progress: .5, page: 2, pages: 6, canBack: true, canForward: false, alert: false,
    color: '#112233', background: '#eeeeee', actions: ['search'], active: [],
  });
  const latest = vi.fn();
  render({ next: latest });
  expect(host.send).toHaveBeenCalledOnce();
  send('next');
  expect(latest).toHaveBeenCalledOnce();
  expect(next).not.toHaveBeenCalled();
  host.active = false;
  render();
  expect(last()).toBeNull();
  expect(target.querySelector('header')).toBeTruthy();
  send('next');
  expect(latest).toHaveBeenCalledOnce();
});

it('dispatches only available commands with a valid fraction, and keeps Back when bars are hidden', () => {
  render();
  send('search');
  send('historyForward');
  send('historyBack');
  send('prev');
  send('alert');
  send('seek', .75);
  for (const bad of [NaN, Infinity, -1, 1.001, '0.5', null, undefined]) send('seek', bad);
  send('toString');
  send('unknown');
  expect(search).toHaveBeenCalledOnce();
  expect(history.mock.calls).toEqual([['back']]);
  expect(prev).toHaveBeenCalledOnce();
  expect(alert.show).not.toHaveBeenCalled();
  expect(seek.mock.calls).toEqual([[.75]]);
  expect(activity).toHaveBeenCalledTimes(4);
  render({ visible: false });
  expect(last().visible).toBe(false);
  send('search');
  send('next');
  send('back');
  expect(search).toHaveBeenCalledOnce();
  expect(next).not.toHaveBeenCalled();
  expect(leave).toHaveBeenCalledOnce();
});

it('disables page boundaries, busy tools, and single-page PDF seeks', () => {
  render({ format: 'pdf', page: 1, pages: 1 });
  for (const command of ['prev', 'next', 'seek']) send(command, .3);
  render({ format: 'pdf', busy: true, progress: 5 });
  expect(last().progress).toBe(1);
  for (const command of ['prev', 'next', 'seek', 'historyBack', 'search']) send(command, .3);
  expect(activity).not.toHaveBeenCalled();
  render({ format: 'pdf', page: 3, pages: 3, canForward: true });
  send('next');
  send('prev');
  send('historyForward');
  send('seek', 1);
  expect(next).not.toHaveBeenCalled();
  expect(prev).toHaveBeenCalledOnce();
  expect(history).toHaveBeenCalledWith('forward');
  expect(seek).toHaveBeenCalledWith(1);
});

it('returns control for sync details, drafts, settings, dialogs and loss of connection', () => {
  alert.problem = 'conflict';
  render();
  expect(last().alert).toBe(true);
  send('alert');
  expect(alert.show).toHaveBeenCalledOnce();
  alert.open = true;
  render();
  expect(last()).toBeNull();
  send('next');
  alert.open = false;
  render();
  act(() => onDrafts?.(true));
  expect(last()).toBeNull();
  send('next');
  act(() => onDrafts?.(false));
  expect(last().format).toBe('epub');
  render({}, true);
  expect(last()).toBeNull();
  send('next');
  render({ webLayer: true });
  send('back');
  expect(leave).not.toHaveBeenCalled();
  render();
  const dialog = document.createElement('dialog');
  document.body.append(dialog);
  dialog.open = true;
  try { send('next'); } finally { dialog.remove(); }
  act(() => reportConnectionLoss());
  expect(last()).toBeNull();
  expect(target.querySelector('header')).toBeTruthy();
  send('next');
  expect(next).not.toHaveBeenCalled();
  act(() => resumeCloud());
  send('next');
  expect(next).toHaveBeenCalledOnce();
  act(() => root.render(null));
  expect(last()).toBeNull();
  send('next');
  expect(next).toHaveBeenCalledOnce();
});

it('keeps global notices reachable until the latest one is dismissed', () => {
  render();
  act(() => notify('first'));
  expect(last()).toBeNull();
  act(() => notify('notice after a failed save'));
  expect(last()).toBeNull();
  expect(target.querySelector('[role=status]')?.textContent).toContain('failed save');
  act(() => target.querySelector<HTMLButtonElement>('[role=status] button')!.click());
  expect(last().format).toBe('epub');
});

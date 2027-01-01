import React, { act } from 'react';
import { createRoot } from 'react-dom/client';
import { afterEach, expect, it, vi } from 'vitest';
import { api } from '../api/client';
import { ReadingPausedContext, useReadingClock } from '../reader/useReadingClock';

afterEach(() => {
  vi.useRealTimers();
  vi.restoreAllMocks();
  vi.unstubAllGlobals();
});

async function setup(narrating = { current: false }) {
  vi.stubGlobal('IS_REACT_ACT_ENVIRONMENT', true);
  vi.useFakeTimers();
  vi.setSystemTime(new Date(2026, 11, 31, 23, 59, 57, 500));
  let focused = true;
  vi.spyOn(document, 'hasFocus').mockImplementation(() => focused);
  const send = vi.spyOn(api, 'addReadingTime').mockResolvedValue();
  const leave = vi.fn();
  const root = createRoot(document.createElement('div'));
  let frameInput!: () => void;
  function Clock({ book }: { book: string }) {
    frameInput = useReadingClock(book, true, () => leave(book), narrating);
    return null;
  }
  const open = async (book: string) => act(async () => root.render(<Clock book={book} />));
  await open('one');
  const event = (name: string) => window.dispatchEvent(new Event(name));
  return {
    open,
    send,
    event,
    leave,
    frameInput,
    focus(value: boolean) {
      focused = value;
      event(value ? 'focus' : 'blur');
    },
    close: async () => act(async () => root.unmount()),
  };
}

it('records whole foreground seconds even when timer callbacks are delayed, with native midnight rounding', async () => {
  const { close, send } = await setup();
  vi.spyOn(performance, 'now').mockReturnValue(performance.now() + 6000);
  await close();
  expect(send.mock.calls).toEqual([
    ['one', { date: '2026-12-31', deltaSeconds: 2 }],
    ['one', { date: '2027-01-01', deltaSeconds: 4 }],
  ]);
});

it('retains short visits and stays stopped from pagehide to pageshow without double charging', async () => {
  const { close, send, leave, event, open } = await setup();
  vi.advanceTimersByTime(4100);
  event('pagehide');
  vi.advanceTimersByTime(30000);
  event('pagehide');
  expect(send.mock.calls.map(([, body]) => body.deltaSeconds)).toEqual([2, 2]);
  expect(leave).toHaveBeenCalledTimes(1);
  event('pageshow');
  vi.advanceTimersByTime(31000);
  await open('two');
  vi.advanceTimersByTime(5000);
  await close();
  expect(leave.mock.calls).toEqual([['one'], ['one'], ['two']]);
  expect(send.mock.calls.map(([book, body]) => [book, body.deltaSeconds])).toEqual([
    ['one', 2],
    ['one', 2],
    ['one', 30],
    ['one', 1],
    ['two', 5],
  ]);
});

it('stops while unfocused, ignores repeated focus and keeps a focused iframe active', async () => {
  const { close, send, event, focus } = await setup();
  vi.advanceTimersByTime(5700);
  focus(false);
  vi.advanceTimersByTime(45000);
  focus(true);
  vi.advanceTimersByTime(3000);
  event('blur'); // focus moved into the book iframe, document still has focus
  event('focus');
  vi.advanceTimersByTime(2700);
  await close();
  expect(send.mock.calls.map(([, body]) => body.deltaSeconds)).toEqual([2, 3, 6]);
});

it('counts quiet reading beyond three minutes and saves the final seconds on exit', async () => {
  const { close, send, event, leave } = await setup();
  vi.advanceTimersByTime(260000);
  expect(send.mock.calls.reduce((sum, [, body]) => sum + body.deltaSeconds, 0)).toEqual(240);
  event('pagehide');
  expect(leave).toHaveBeenCalledWith('one');
  event('pageshow');
  vi.advanceTimersByTime(215000);
  event('keydown');
  vi.advanceTimersByTime(5400);
  await close();
  expect(send.mock.calls.reduce((sum, [, body]) => sum + body.deltaSeconds, 0)).toEqual(480);
});

it('excludes a hidden tab even when the document still claims focus', async () => {
  const { close, send, event, leave } = await setup();
  const hidden = vi.spyOn(document, 'hidden', 'get');
  vi.advanceTimersByTime(4300);
  hidden.mockReturnValue(true);
  document.dispatchEvent(new Event('visibilitychange'));
  event('focus');
  vi.advanceTimersByTime(40000);
  hidden.mockReturnValue(false);
  document.dispatchEvent(new Event('visibilitychange'));
  vi.advanceTimersByTime(4400);
  await close();
  expect(leave).toHaveBeenCalledTimes(2);
  expect(send.mock.calls.map(([, body]) => body.deltaSeconds)).toEqual([2, 2, 4]);
});

it('keeps long foreground narration active, stops on blur, and continues focused reading after pause', async () => {
  const narrating = { current: true };
  const { close, send, focus } = await setup(narrating);
  const total = () => send.mock.calls.reduce((sum, [, body]) => sum + body.deltaSeconds, 0);
  vi.advanceTimersByTime(310000);
  focus(false);
  expect(total()).toBe(310);
  vi.advanceTimersByTime(240000);
  expect(total()).toBe(310);
  focus(true);
  vi.advanceTimersByTime(230000);
  narrating.current = false;
  vi.advanceTimersByTime(250000);
  await close();
  expect(total()).toBe(310 + 230 + 250);
});

it('does not start a parallel clock when narration begins during quiet reading', async () => {
  const narrating = { current: false };
  const { close, send } = await setup(narrating);
  vi.advanceTimersByTime(240000);
  narrating.current = true;
  vi.advanceTimersByTime(201000);
  await close();
  expect(send.mock.calls.reduce((sum, [, body]) => sum + body.deltaSeconds, 0)).toBe(240 + 201);
});

it('counts active iframe turns once, continues while still and ignores turns while away', async () => {
  const { close, send, event, frameInput } = await setup();
  const total = () => send.mock.calls.reduce((sum, [, body]) => sum + body.deltaSeconds, 0);
  for (let minute = 0; minute < 4; minute++) {
    vi.advanceTimersByTime(60000);
    frameInput();
  }
  expect(total()).toBe(240);
  vi.advanceTimersByTime(240000);
  expect(total()).toBe(480);
  frameInput();
  vi.advanceTimersByTime(5000);
  event('pagehide');
  frameInput();
  vi.advanceTimersByTime(60000);
  await close();
  expect(total()).toBe(485);
  expect(send.mock.calls.every(([book]) => book === 'one')).toBe(true);
});

it('retains foreground time when a turn beats the first delayed timer', async () => {
  const { close, send, frameInput } = await setup();
  const start = performance.now();
  vi.setSystemTime(Date.now() + 240000);
  const clock = vi.spyOn(performance, 'now').mockReturnValue(start + 240000);
  frameInput();
  clock.mockReturnValue(start + 245000);
  await close();
  expect(send.mock.calls.reduce((sum, [, body]) => sum + body.deltaSeconds, 0)).toBe(245);
});

it('counts active app playback across lock and stops on pause, exit or lost connection', async () => {
  const speaking = { current: false };
  const { close, send, event, focus, leave } = await setup(speaking);
  const total = () => send.mock.calls.reduce((sum, [, body]) => sum + body.deltaSeconds, 0);
  vi.advanceTimersByTime(2000);
  speaking.current = true;
  event('anx:native-narrating');
  focus(false);
  vi.advanceTimersByTime(9500);
  speaking.current = false;
  event('anx:native-narrating');
  vi.advanceTimersByTime(75000);
  expect(total()).toBe(11);
  expect(leave).toHaveBeenCalledTimes(1);
  speaking.current = true;
  event('anx:native-narrating');
  vi.advanceTimersByTime(6500);
  event('anx:native-leave');
  event('anx:native-leave');
  vi.advanceTimersByTime(8000);
  expect(total()).toBe(18);
  expect(leave).toHaveBeenCalledTimes(2);
  event('anx:native-resume');
  vi.advanceTimersByTime(8000);
  event('offline');
  event('anx:native-narrating');
  vi.advanceTimersByTime(67000);
  await close();
  expect(total()).toBe(26);
});

it('does not convert ordinary browser background audio into a foreground visit', async () => {
  const { close, send, focus } = await setup({ current: true });
  vi.advanceTimersByTime(3000);
  focus(false);
  vi.advanceTimersByTime(60000);
  await close();
  expect(send.mock.calls.map(([, body]) => body.deltaSeconds)).toEqual([2, 1]);
});

it('sums short locked playback fragments without charging for the gaps between them', async () => {
  const speaking = { current: false };
  const { close, send, event, focus } = await setup(speaking);
  focus(false);
  for (let sentence = 0; sentence < 10; sentence++) {
    speaking.current = true;
    event('anx:native-narrating');
    vi.advanceTimersByTime(600);
    speaking.current = false;
    event('anx:native-narrating');
    vi.advanceTimersByTime(1900);
  }
  await close();
  expect(send.mock.calls.reduce((sum, [, body]) => sum + body.deltaSeconds, 0)).toBe(6);
});

it('waits for a readable page and pauses behind settings even if the document has focus', async () => {
  vi.stubGlobal('IS_REACT_ACT_ENVIRONMENT', true);
  vi.useFakeTimers();
  vi.setSystemTime(new Date(2026, 11, 31, 12));
  vi.spyOn(document, 'hasFocus').mockReturnValue(true);
  const send = vi.spyOn(api, 'addReadingTime').mockResolvedValue();
  const opened = vi.spyOn(api, 'recordReadingOpen').mockResolvedValue();
  const root = createRoot(document.createElement('div'));
  function Clock({ ready }: { ready: boolean }) {
    useReadingClock('one', ready, () => {});
    return null;
  }
  const show = async (ready: boolean, paused: boolean) => act(async () => root.render(
    <ReadingPausedContext.Provider value={paused}><Clock ready={ready} /></ReadingPausedContext.Provider>,
  ));
  await show(false, false);
  vi.advanceTimersByTime(90000);
  await show(true, false);
  vi.advanceTimersByTime(2000);
  await show(true, true);
  vi.advanceTimersByTime(90000);
  await show(true, false);
  vi.advanceTimersByTime(3000);
  await act(async () => root.unmount());
  expect(send.mock.calls.map(([, body]) => body.deltaSeconds)).toEqual([2, 3]);
  expect(opened).toHaveBeenCalledOnce();
});

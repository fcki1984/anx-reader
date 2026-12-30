import React, { act } from 'react';
import { createRoot } from 'react-dom/client';
import { afterEach, expect, it, vi } from 'vitest';
import { api } from '../api/client';
import { useReadingClock } from '../reader/useReadingClock';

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

it('stays stopped from pagehide to pageshow and never joins short sessions or double charges after return', async () => {
  const { close, send, leave, event, open } = await setup();
  vi.advanceTimersByTime(4100);
  event('pagehide');
  vi.advanceTimersByTime(30000);
  event('pagehide');
  expect(send).not.toHaveBeenCalled();
  expect(leave).toHaveBeenCalledTimes(1);
  event('pageshow');
  vi.advanceTimersByTime(31000);
  await open('two');
  vi.advanceTimersByTime(5000);
  await close();
  expect(leave.mock.calls).toEqual([['one'], ['one'], ['two']]);
  expect(send.mock.calls.map(([book, body]) => [book, body.deltaSeconds])).toEqual([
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
  expect(send.mock.calls.map(([, body]) => body.deltaSeconds)).toEqual([2, 3, 5]);
});

it('caps an idle visit, still saves progress and resumes after input', async () => {
  const { close, send, event, leave } = await setup();
  vi.advanceTimersByTime(260000);
  expect(send.mock.calls.reduce((sum, [, body]) => sum + body.deltaSeconds, 0)).toEqual(180);
  event('pagehide');
  expect(leave).toHaveBeenCalledWith('one');
  event('pageshow');
  vi.advanceTimersByTime(215000);
  event('keydown');
  vi.advanceTimersByTime(5400);
  await close();
  expect(send.mock.calls.reduce((sum, [, body]) => sum + body.deltaSeconds, 0)).toEqual(365);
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
  expect(send).not.toHaveBeenCalled();
});

it('keeps long foreground narration active, stops on blur, then obeys the normal idle limit after pause', async () => {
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
  expect(total()).toBe(310 + 230 + 180);
});

it('resumes when queued speech actually starts without backfilling the previous idle gap', async () => {
  const narrating = { current: false };
  const { close, send } = await setup(narrating);
  vi.advanceTimersByTime(240000);
  narrating.current = true;
  vi.advanceTimersByTime(201000);
  await close();
  expect(send.mock.calls.reduce((sum, [, body]) => sum + body.deltaSeconds, 0)).toBe(180 + 200);
});

it('counts active iframe turns once, resumes immediately after idle and ignores turns while away', async () => {
  const { close, send, event, frameInput } = await setup();
  const total = () => send.mock.calls.reduce((sum, [, body]) => sum + body.deltaSeconds, 0);
  for (let minute = 0; minute < 4; minute++) {
    vi.advanceTimersByTime(60000);
    frameInput();
  }
  expect(total()).toBe(240);
  vi.advanceTimersByTime(240000);
  expect(total()).toBe(420);
  frameInput();
  vi.advanceTimersByTime(5000);
  event('pagehide');
  frameInput();
  vi.advanceTimersByTime(60000);
  await close();
  expect(total()).toBe(425);
  expect(send.mock.calls.every(([book]) => book === 'one')).toBe(true);
});

it('does not backfill inactivity when a turn beats the first delayed timer', async () => {
  const { close, send, frameInput } = await setup();
  const start = performance.now();
  vi.setSystemTime(Date.now() + 240000);
  const clock = vi.spyOn(performance, 'now').mockReturnValue(start + 240000);
  frameInput();
  clock.mockReturnValue(start + 245000);
  await close();
  expect(send.mock.calls.reduce((sum, [, body]) => sum + body.deltaSeconds, 0)).toBe(185);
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
  expect(total()).toBe(17);
  expect(leave).toHaveBeenCalledTimes(2);
  event('anx:native-resume');
  vi.advanceTimersByTime(8000);
  event('offline');
  event('anx:native-narrating');
  vi.advanceTimersByTime(67000);
  await close();
  expect(total()).toBe(17);
});

it('does not convert ordinary browser background audio into a foreground visit', async () => {
  const { close, send, focus } = await setup({ current: true });
  vi.advanceTimersByTime(3000);
  focus(false);
  vi.advanceTimersByTime(60000);
  await close();
  expect(send).not.toHaveBeenCalled();
});

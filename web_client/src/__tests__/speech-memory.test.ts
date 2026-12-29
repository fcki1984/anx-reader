import { cloudState, resetCloudState } from '../api/cloudState';
import { afterEach, expect, it } from 'vitest';
import { SpeechMemory, speechLimit, speechLimitKey } from '../reader/speechMemory';

afterEach(() => { resetCloudState(); localStorage.clear(); });
it('keeps only the configured byte limit and the 64 most recently used clips', () => {
  const memory = new SpeechMemory();
  const tiny = new Blob(['abc']);
  for (let i = 0; i < 64; i++) memory.put(String(i), tiny, 0);
  expect(memory.get('0')).toBe(tiny);
  memory.put('64', tiny, 0);
  expect(memory.get('1')).toBeUndefined();
  expect(memory.bytes).toBe(192);
  memory.setLimit(1);
  const clip = new Blob([new Uint8Array(1024 ** 2)]);
  memory.put('long', clip, 0);
  expect(memory.bytes).toBe(1024 ** 2);
  expect(memory.get('0')).toBeUndefined();
  memory.put('oversize', new Blob([clip, '!']), 0);
  expect(memory.get('long')).toBe(clip);
  expect(memory.get('oversize')).toBeUndefined();
});
it('does not reinsert late clips after a clear or disabling and enabling cache', () => {
  const first = new SpeechMemory(),
    second = new SpeechMemory();
  const clip = new Blob(['sound']);
  second.put('other', clip, 0);
  first.clear();
  first.put('late', clip, 0);
  expect(first.bytes).toBe(0);
  first.put('new', clip, 1);
  expect(first.bytes).toBe(5);
  first.setLimit(0);
  first.setLimit(8);
  first.put('late', clip, 1);
  expect(first.bytes).toBe(0);
  expect(second.bytes).toBe(5);
  expect(localStorage.length).toBe(0);
});
it('saves only a valid numeric limit in the library namespace', () => {
  expect(speechLimit()).toBe(8);
  localStorage.setItem(speechLimitKey(), '0');
  expect(speechLimit()).toBe(8);
  cloudState.setItem(speechLimitKey(), '256');
  expect(speechLimit()).toBe(8);
  cloudState.setItem(speechLimitKey(), '0');
  expect(speechLimit()).toBe(0);
  const m = new SpeechMemory();
  m.put('sample', new Blob(['clip']), 0);
  expect(m.bytes).toBe(0);
});

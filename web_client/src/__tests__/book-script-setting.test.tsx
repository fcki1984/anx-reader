import { QueryClient, QueryClientProvider } from '@tanstack/react-query';
import { act } from 'react';
import { createRoot } from 'react-dom/client';
import { afterEach, beforeEach, expect, it, vi } from 'vitest';
import { BookScriptSetting, useBookExercises } from '../reader/BookScriptSetting';

const state = vi.hoisted(() => ({
  checked: false,
  failed: false,
  ready: true,
  saving: false,
  conflicts: [] as string[],
  values: {} as Record<string, unknown>,
  save: vi.fn(async (_patch: Record<string, unknown>) => {}),
  refresh: vi.fn(),
}));

vi.mock('../theme/sharedPreferences', () => ({
  useSharedPreferences: (group: string) => {
    expect(group).toBe('reading');
    return state;
  },
}));

const field = 'epubIsolatedExercises';
const host = document.createElement('div');
let root: ReturnType<typeof createRoot>;

function Reader() {
  return <span>{useBookExercises() ? 'enabled' : 'off'}</span>;
}
function renderReader(key = 'one') {
  act(() => root.render(<Reader key={key} />));
  return host.textContent;
}
beforeEach(() => {
  vi.stubGlobal('IS_REACT_ACT_ENVIRONMENT', true);
  Object.assign(state, { checked: false, failed: false, ready: true, saving: false, values: {}, conflicts: [] });
  root = createRoot(host);
});
afterEach(() => {
  act(() => root.unmount());
  vi.clearAllMocks();
  vi.unstubAllGlobals();
});

it('waits for a fresh library value and snapshots the first response until reopen', () => {
  state.values = { [field]: true };
  expect(renderReader()).toBe('off');
  state.checked = true;
  expect(renderReader()).toBe('enabled');
  state.values = { [field]: false };
  expect(renderReader()).toBe('enabled');
  expect(renderReader('two')).toBe('off');
  state.values = { [field]: true };
  expect(renderReader('two')).toBe('off');
  expect(renderReader('three')).toBe('enabled');
  expect(state.save).not.toHaveBeenCalled();
});

it.each([
  { values: { allowScript: true, enableJsForEpub: true } },
  { values: { [field]: 'true' } },
  { values: { [field]: true }, conflicts: [field] },
  { values: { [field]: true }, failed: true },
])('fails closed on legacy, malformed, conflicting or unavailable settings %j', (snapshot) => {
  Object.assign(state, { checked: true }, snapshot);
  expect(renderReader()).toBe('off');
});

it('only patches a user-edited boolean and exposes a failed write without granting access', async () => {
  state.values = { [field]: true };
  const client = new QueryClient();
  const render = () => act(() => root.render(
    <QueryClientProvider client={client}><BookScriptSetting /></QueryClientProvider>,
  ));
  render();
  const checkbox = host.querySelector('input')!;
  expect(checkbox.disabled).toBe(true);
  expect(checkbox.checked).toBe(false);
  state.checked = true;
  state.values = {};
  render();
  state.save.mockRejectedValueOnce(Error('offline'));
  await act(async () => checkbox.click());
  expect(state.save).toHaveBeenCalledExactlyOnceWith({ [field]: true });
  expect(checkbox.checked).toBe(false);
  expect(host.querySelector('[role=alert]')).not.toBeNull();
  state.conflicts = [field];
  render();
  expect(checkbox.disabled).toBe(true);
  expect(host.textContent).toContain('1 项冲突');
});

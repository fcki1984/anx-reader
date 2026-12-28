import { act, StrictMode } from 'react';
import { createRoot } from 'react-dom/client';
import { afterEach, expect, it, vi } from 'vitest';
import { onDemand } from '../components/onDemand';

function fixture() {
  vi.stubGlobal('IS_REACT_ACT_ENVIRONMENT', true);
  const target = document.createElement('main');
  const root = createRoot(target);
  return { target, root };
}

afterEach(() => vi.unstubAllGlobals());

it('allows retry without dropping the latest book or surfacing raw network errors', async () => {
  const { root, target } = fixture();
  const Render = ({ book }: { book: string }) => <p>{book}</p>;
  const load = vi.fn<() => Promise<typeof Render>>()
    .mockRejectedValueOnce(new Error('private download URL'))
    .mockResolvedValueOnce(Render);
  const Reader = onDemand(load, '原书');
  await act(async () => root.render(<StrictMode><Reader book="A" /></StrictMode>));
  expect(load).toHaveBeenCalledTimes(1);
  expect(target.querySelector('[role=alert]')!.textContent).toMatch(/原书加载失败/);
  expect(target.textContent).not.toContain('private');
  await act(async () => root.render(<StrictMode><Reader book="B" /></StrictMode>));
  await act(async () => target.querySelector('button')!.click());
  expect(load).toHaveBeenCalledTimes(2);
  expect(target.textContent).toBe('B');
  act(() => root.unmount());
});

it('closing during a download never reopens the reader when the module arrives', async () => {
  const { root, target } = fixture();
  const Render = ({ book }: { book: string }) => <p>{book}</p>;
  let finish!: (view: typeof Render) => void;
  const load = vi.fn(() => new Promise<typeof Render>((resolve) => (finish = resolve)));
  const Reader = onDemand(load, '文档');
  const leave = () => root.render(<div>笔记列表</div>);
  act(() => root.render(<Reader book="A" loadExit={{ label: '返回笔记', leave }} />));
  expect(target.querySelector('[role=status]')).not.toBeNull();
  act(() => target.querySelector('button')!.click());
  await act(async () => finish(Render));
  expect(target.textContent).toBe('笔记列表');
  act(() => root.render(<Reader book="B" />));
  expect(target.textContent).toBe('B');
  expect(load).toHaveBeenCalledTimes(1);
  act(() => root.unmount());
});

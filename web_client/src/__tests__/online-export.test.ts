import { beforeEach, describe, expect, it, vi } from 'vitest';
import { triggerDownload } from '../reader/locators';

const bridge = vi.hoisted(() => ({ export: vi.fn<(...args: unknown[]) => Promise<boolean | null>>() }));
vi.mock('../nativeHost', () => ({ nativeExport: bridge.export }));

beforeEach(() => {
  bridge.export.mockReset();
  vi.stubGlobal('URL', {
    createObjectURL: vi.fn(() => 'blob:test-export'),
    revokeObjectURL: vi.fn(),
  });
});

describe('online export bridge', () => {
  it('uses the native text export and keeps content in the selected request', async () => {
    bridge.export.mockResolvedValue(true);
    const click = vi.spyOn(HTMLAnchorElement.prototype, 'click').mockImplementation(() => {});
    triggerDownload('notes.md', '# notes', 'text/markdown;charset=utf-8');
    await vi.waitFor(() => expect(bridge.export).toHaveBeenCalledOnce());
    expect(bridge.export).toHaveBeenCalledWith({
      kind: 'text', fileName: 'notes.md', content: '# notes', mimeType: 'text/markdown;charset=utf-8',
    });
    expect(click).not.toHaveBeenCalled();
    click.mockRestore();
  });

  it('falls back in a browser and suppresses fallback when the native picker is cancelled', async () => {
    const click = vi.spyOn(HTMLAnchorElement.prototype, 'click').mockImplementation(() => {});
    bridge.export.mockResolvedValue(null);
    triggerDownload('notes.txt', 'one', 'text/plain');
    await vi.waitFor(() => expect(click).toHaveBeenCalledOnce());
    click.mockClear();

    bridge.export.mockResolvedValue(false);
    triggerDownload('notes.txt', 'two', 'text/plain');
    await vi.waitFor(() => expect(bridge.export).toHaveBeenCalledTimes(2));
    await new Promise(resolve => setTimeout(resolve, 0));
    expect(click).not.toHaveBeenCalled();
    click.mockRestore();
  });
});

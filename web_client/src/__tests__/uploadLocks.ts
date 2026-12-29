import { vi } from 'vitest';

// One same-origin lock manager shared by all simulated pages in this test.
// request() keeps ownership until its callback's promise settles.
export function mockWebLocks() {
  const held = new Set<string>();
  const locks = {
    query: async () => ({ held: Array.from(held, (name) => ({ name })) }),
    request: async (
      name: string,
      options: { ifAvailable: boolean },
      use: (lock: null | { name: string }) => void | Promise<void>,
    ) => {
      if (!options.ifAvailable) throw new Error('Tests require non-blocking Web Locks');
      if (held.has(name)) return use(null);
      held.add(name);
      try {
        await use({ name });
      } finally {
        held.delete(name);
      }
    },
  };
  vi.stubGlobal('navigator', { userAgent: navigator.userAgent, locks });
  return held;
}

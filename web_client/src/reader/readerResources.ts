// Clearing the browser's file cache must leave mounted readers and installed
// fonts usable. A change of session or library revokes every handle.
type Reason = 'cache' | 'session';
const disposers = new Set<(reason: Reason) => void>();

export function onResourceClear(dispose: (reason: Reason) => void) {
  disposers.add(dispose);
  return () => { disposers.delete(dispose); };
}

export function clearReaderResources(reason: Reason = 'session') {
  for (const dispose of [...disposers]) dispose(reason);
}

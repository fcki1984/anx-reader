import { stateChange } from '../api/cloudState';

// The app loads a fresh library snapshot before mounting any reader. Local
// edits update their own controls. Only external writes arrive on this event.
export function onReaderStateChange(refresh: (keys: string[]) => void) {
  const receive = (event: Event) => refresh((event as CustomEvent<string[]>).detail);
  window.addEventListener(stateChange, receive);
  return () => window.removeEventListener(stateChange, receive);
}

import { vi } from 'vitest';
import { api } from '../api/client';

// Reuse each fixture's conditional write and model doubles on the two
// server-side stages of a single POST. The wire contract has separate tests.
export function mockChatSubmission() {
  const generate = vi.fn<typeof api.streamAiChat>().mockResolvedValue(undefined);
  vi.spyOn(api, 'listAiTurns').mockResolvedValue({ turns: [] });
  vi.spyOn(api, 'streamAiChat').mockImplementation(async (payload, handlers) => {
    handlers.onDispatch?.();
    const saved = payload.sessionWrite ? await api.upsertAiSession(payload.sessionId!, payload.sessionWrite) : undefined;
    handlers.onAccepted?.({
      requestId: 'generation', submissionId: payload.submissionId!,
      revision: saved?.seq ?? payload.revision, session: saved?.session,
    });
    let finished = false;
    await generate(payload, { ...handlers, onDone: answer => {
      finished = true;
      handlers.onDone?.(answer);
    }, onError: message => {
      finished = true;
      handlers.onError?.(message);
    } });
    if (finished || !saved) return;
    // The fixture may leave the transcript at its previous revision.
    // End an otherwise empty synthetic stream without an invented network error.
    handlers.onDone?.({ text: '', citations: [], interruption: 'stopped' });

  });
  return generate;
}

import { api } from '../api/client';
import type { TtsServiceConfig } from '../api/types';
import { SpeechMemory } from './speechMemory';

export function speechClip(
  config: TtsServiceConfig,
  voice: string,
  rate: number,
  pitch: number,
  text: string,
  version?: number,
) {
  const { engine, baseUrl, model } = config;
  const clientRate =
    engine === 'openai' && (/\/chat\/completions\/?(?:\?|$)/.test(baseUrl) || /^grok-voice/i.test(model));
  const payload = {
    text,
    speed: clientRate ? 1 : rate,
    pitch,
    voice,
    target: { engine, baseUrl, model },
  };
  return { id: JSON.stringify([payload, config.instructions, version]), payload, clientRate, version };
}

type Clip = ReturnType<typeof speechClip>;
type Lookahead = { controller: AbortController; id?: string; audio?: Promise<Blob> };

// One speculative sentence per player. The narration cursor remains authoritative:
// only the text actually reached by Next can claim its matching request.
export class SpeechPlayback {
  readonly memory = new SpeechMemory();
  private next?: Lookahead;

  constructor(private readonly onSize: (bytes: number) => void) {}

  // A pending lookup belongs to the old cursor. An already started request
  // can still be claimed after the move if its complete synthesis key matches.
  advance() {
    if (!this.next?.audio) this.discard();
  }

  discard() {
    this.next?.controller.abort();
    this.next = undefined;
  }

  prepare(peek: (signal: AbortSignal) => Promise<string>, describe: (text: string) => Clip) {
    if (this.next || !this.memory.enabled) return;
    const slot: Lookahead = { controller: new AbortController() };
    this.next = slot;
    const signal = slot.controller.signal;
    // A slow cursor lookup must never delay a real move or send text after it.
    void peek(signal)
      .then((text) => {
        if (signal.aborted || this.next !== slot || !text.trim()) return;
        const clip = describe(text.trim());
        slot.id = clip.id;
        slot.audio = this.load(clip, signal);
        // Surface a synthesis error only if this exact sentence is reached.
        // Retain the rejection so we never retry a billable request implicitly.
        void slot.audio.catch(() => {});
      })
      .catch(() => {
        // If the passive lookup isn't available, use normal foreground narration.
      });
  }

  async take(clip: Clip, signal: AbortSignal) {
    const slot = this.next;
    this.next = undefined;
    if (slot?.id !== clip.id || !slot.audio) {
      slot?.controller.abort();
      return this.load(clip, signal);
    }
    const abort = () => slot.controller.abort();
    signal.addEventListener('abort', abort);
    try {
      return await slot.audio;
    } finally {
      signal.removeEventListener('abort', abort);
    }
  }

  forget(id: string) {
    this.memory.delete(id);
    this.onSize(this.memory.bytes);
  }

  private async load({ id, payload, version }: Clip, signal: AbortSignal) {
    const cached = this.memory.get(id);
    if (cached) return cached;
    if (!navigator.onLine) throw new Error('暂时连不上云书库，请重新连接后重试');
    const revision = this.memory.revision;
    const blob = await api.synthesizeTts(payload, signal, version);
    signal.throwIfAborted();
    if (!blob.size || !blob.type.startsWith('audio/')) throw new Error('服务未返回有效音频');
    this.memory.put(id, blob, revision);
    this.onSize(this.memory.bytes);
    return blob;
  }
}

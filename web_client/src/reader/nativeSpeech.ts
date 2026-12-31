import { nativeSpeechCommand } from '../nativeHost';
import { visitSignal } from '../api/cloudConnection';

export type SystemVoice = [id: string, label: string, locale: string];
type Control = 'pause' | 'play' | 'nexttrack' | 'previoustrack' | 'stop';
type Packet = { id: string; event: string; turn?: number; voices?: SystemVoice[] };
const channel = 'anx:native-speech';
let counter = 0;
const nextId = () => Date.now().toString(36) + '-' + ++counter;

export function systemVoices(signal: AbortSignal): Promise<SystemVoice[]> {
  const id = nextId();
  return new Promise((resolve) => {
    const receive = (e: Event) => {
      const data = (e as CustomEvent<Packet>).detail;
      if (data?.id === id && data.event === 'voices') finish(data.voices ?? []);
    };
    const abort = () => finish([]);
    function finish(voices: SystemVoice[]) {
      clearTimeout(timer);
      signal.removeEventListener('abort', abort);
      window.removeEventListener(channel, receive);
      resolve(voices);
    }
    const timer = setTimeout(abort, 10000);
    window.addEventListener(channel, receive);
    if (signal.aborted) return abort();
    signal.addEventListener('abort', abort);
    void nativeSpeechCommand({ op: 'voices', id }).then(ok => { if (!ok) abort(); });
  });
}

// Transfer only the clip already fetched by SpeechPlayback. The host never
// receives a provider URL, credentials, or instructions to synthesize online.
function encode(blob: Blob): Promise<string> {
  return new Promise((resolve, reject) => {
    const reader = new FileReader();
    reader.onload = () => resolve(String(reader.result).split(',')[1]);
    reader.onerror = () => reject(new Error('无法读取朗读音频'));
    reader.readAsDataURL(blob);
  });
}

let owner: NativeSpeech | undefined;
export class NativeSpeech {
  readonly id = nextId();
  private turn = 0;
  private signal: AbortSignal;
  private available?: Promise<SystemVoice[]>;
  private playing?: () => void;
  private finish?: (error?: Error) => void;
  private wake?: () => void;
  private paused = false;
  private closed = false;
  replacing = false;
  constructor(signal: AbortSignal, private action?: (key: Control) => void) {
    this.signal = visitSignal(signal);
  }

  // One host session may contain many sentences or a long selection.
  voices() {
    return this.available ??= systemVoices(this.signal);
  }

  async open() {
    this.signal.throwIfAborted();
    if (owner) throw new Error('请先停止正在播放的朗读。');
    owner = this;
    this.signal.addEventListener('abort', this.close);
    window.addEventListener(channel, this.receive);
    if (!await this.send('begin', { preview: !this.action })) {
      this.close();
      throw new Error('无法启动朗读，请检查媒体权限后重试');
    }
    this.signal.throwIfAborted();
  }

  private send(op: string, data?: Record<string, unknown>) {
    if (this.closed || this.signal.aborted) return Promise.resolve(false);
    return nativeSpeechCommand({ ...data, op, id: this.id });
  }

  private receive = (event: Event) => {
    const data = (event as CustomEvent<Packet>).detail;
    if (this.closed || this.signal.aborted || data?.id !== this.id) return;
    if (data.event === 'stop' || data.event === 'pause' || data.event === 'play' ||
        data.event === 'nexttrack' || data.event === 'previoustrack') {
      if (this.action) this.action(data.event);
      else this.close();
      return;
    }
    if (data.turn !== this.turn) return;
    if (data.event === 'playing' && !this.paused) this.playing?.();
    if (data.event === 'ended') this.finish?.();
    if (data.event === 'error') this.finish?.(new Error('无法播放，请检查音频或已安装的系统音色'));
  };

  close = () => {
    if (this.closed) return;
    this.closed = true;
    if (owner !== this) return;
    owner = undefined;
    window.removeEventListener(channel, this.receive);
    this.signal.removeEventListener('abort', this.close);
    this.wake?.();
    this.finish?.(new Error('已停止'));
    void nativeSpeechCommand({ op: 'stop', id: this.id, replacing: this.replacing });
  };

  // Pausing while a response is in flight keeps that response for Resume.
  // It must neither issue another synthesis nor advance the reading cursor.
  async ready() {
    while (this.paused && !this.closed) {
      await new Promise<void>(resolve => { this.wake = resolve; });
    }
    if (this.closed) throw new Error('已停止');
    this.signal.throwIfAborted();
  }

  pause(paused: boolean) {
    if (this.paused === paused || this.closed) return;
    this.paused = paused;
    void this.send(paused ? 'pause' : 'resume').then(ok => {
      if (!ok && !this.closed) this.close();
      if (!paused) this.wake?.();
    });
  }

  volume(value: number) {
    void this.send('volume', { volume: value });
  }

  async play(source: { text: string; rate: number; volume: number; pitch: number; voice: string }
    | { audio: Blob; rate: number; volume: number }, playing?: () => void) {
    const data = 'audio' in source
      ? { bytes: await encode(source.audio), mime: source.audio.type, volume: source.volume, rate: source.rate }
      : source;
    await this.ready();
    const turn = ++this.turn;
    await new Promise<void>((resolve, reject) => {
      this.playing = playing;
      this.finish = (error) => {
        this.playing = this.finish = undefined;
        if (error) reject(error);
        else resolve();
      };
      void this.send('play', { ...data, turn }).then(ok => {
        if (!ok && this.turn === turn) this.finish?.(new Error('无法播放，请检查音频或已安装的系统音色'));
      });
    });
    await this.ready();
  }
}

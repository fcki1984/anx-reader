import { useContext, useLayoutEffect, useRef, useState, useSyncExternalStore } from 'react';
import { cloudAvailable, observeConnection } from '../api/cloudConnection';
import { useNoticeVisible } from '../components/Notifications';
import { useReadingAlert } from '../components/ReadingSyncStatus';
import { nativeReaderState, useNativeHost } from '../nativeHost';
import { useAnxTheme } from '../theme/ThemeContext';
import { ReadingPausedContext } from './useReadingClock';

type ReaderControls = {
  format: 'epub' | 'pdf';
  title: string;
  subtitle: string;
  visible: boolean;
  busy: boolean;
  progress: number;
  page: number;
  pages: number;
  canBack: boolean;
  canForward: boolean;
  tools: Record<string, () => void>;
  active: string[];
  webLayer: boolean;
  activity: () => void;
  leave: () => void;
  history: (direction: 'back' | 'forward') => void;
  prev: () => void;
  next: () => void;
  seek: (value: number) => void;
};

// Flutter draws only the two floating bars. The document and every layer
// stay in the same reader, including while the host gives control back.
export function useNativeReader(reader: ReaderControls) {
  const host = useNativeHost();
  const paused = useContext(ReadingPausedContext);
  const online = useSyncExternalStore(observeConnection, cloudAvailable);
  const alert = useReadingAlert();
  const notice = useNoticeVisible();
  const { tokens } = useAnxTheme();
  const [drafts, setDrafts] = useState(false);
  const native = host && online && !paused && !alert.open && !notice && !drafts && !reader.webLayer;
  const last = useRef<string>(undefined);

  useLayoutEffect(() => {
    if (!host) return;
    return () => {
      if (last.current && last.current !== 'null') nativeReaderState(null);
      last.current = undefined;
    };
  }, [host]);

  useLayoutEffect(() => {
    if (!host) return;
    // Keep callbacks, anchors, drafts and selections out of the host message.
    const state = native ? {
      format: reader.format, title: reader.title, subtitle: reader.subtitle,
      visible: reader.visible, busy: reader.busy,
      color: tokens.onSurface, background: tokens.surfaceContainer,
      progress: Number.isFinite(reader.progress) ? Math.min(1, Math.max(0, reader.progress)) : 0,
      page: reader.page, pages: reader.pages,
      actions: Object.keys(reader.tools), active: reader.active,
      canBack: reader.canBack, canForward: reader.canForward, alert: !!alert.problem,
    } : null;
    const serialized = JSON.stringify(state);
    if (last.current !== serialized) {
      last.current = serialized;
      nativeReaderState(state);
    }
    if (!native) return;

    // Always use the current render's callbacks, even when the displayed
    // values haven't changed. Never replay a command behind a Web dialog.
    const run = (event: Event) => {
      const detail = (event as CustomEvent).detail;
      if (!detail || typeof detail.action !== 'string' || !cloudAvailable() ||
          document.querySelector('dialog[open]')) return;
      const { action, value } = detail;
      if (action === 'back') return reader.leave();
      if (!reader.visible) return;
      if (action === 'alert' && alert.problem) return alert.show();
      if (reader.busy) return;
      let execute: (() => void) | undefined;
      switch (action) {
        case 'historyBack':
          if (reader.canBack) execute = () => reader.history('back');
          break;
        case 'historyForward':
          if (reader.canForward) execute = () => reader.history('forward');
          break;
        case 'prev':
          if (reader.format !== 'pdf' || reader.page > 1) execute = reader.prev;
          break;
        case 'next':
          if (reader.format !== 'pdf' || reader.page < reader.pages) execute = reader.next;
          break;
        case 'seek':
          if (Number.isFinite(value) && value >= 0 && value <= 1 &&
              (reader.format !== 'pdf' || reader.pages > 1)) execute = () => reader.seek(value);
          break;
        default:
          if (Object.hasOwn(reader.tools, action)) execute = reader.tools[action];
      }
      if (!execute) return;
      reader.activity();
      execute();
    };
    window.addEventListener('anx:native-reader-action', run);
    return () => window.removeEventListener('anx:native-reader-action', run);
  });
  return { native, onDrafts: host ? setDrafts : undefined };
}

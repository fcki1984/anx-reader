import { useCallback, useEffect, useRef, useState, type RefObject } from 'react';
import type { Outline } from './epubOutline';
import type { FoliateBridge, RelocatedPayload } from './foliateBridge';

type Heading = Pick<RelocatedPayload, 'chapterTitle' | 'chapterHref'>;

// Each frame has its own visible range and original chapter. Applying an
// outline only changes labels and chapter navigation, never the reading CFI.
export function useEpubLocation(
  bridge: RefObject<FoliateBridge | null>,
  ready: boolean,
  outline: Outline | undefined,
  notify: (message: string) => void,
) {
  const [location, setLocation] = useState<RelocatedPayload | null>(null);
  const original = useRef<Heading>({});
  const relocate = useCallback((loc: RelocatedPayload) => {
    original.current = {
      chapterTitle: loc.originalTitle ?? loc.chapterTitle,
      chapterHref: loc.originalHref ?? loc.chapterHref,
    };
    setLocation(loc);
  }, []);

  useEffect(() => {
    if (!ready || !bridge.current) return;
    let live = true;
    void bridge.current
      .call<Heading | null>('__anxChapters', outline?.rows ?? [])
      .then((chapter) => {
        if (!live) return;
        const { chapterTitle, chapterHref } = chapter ?? original.current;
        setLocation((old) => old && { ...old, chapterTitle, chapterHref });
      })
      .catch(() => {
        if (live) notify('无法定位分章目录，请恢复原目录。');
      });
    return () => {
      live = false;
    };
  }, [bridge, outline, ready, notify]);
  return [location, relocate] as const;
}

import { useEffect, useRef, useState } from 'react';
import { selectionPreferenceKey, selectionPreferences, type SelectionConsent } from './selectionPreferences';

export type AutomaticTranslation = {
  automatic: SelectionConsent;
  stillSelected: () => Promise<boolean>;
};

// Only a final, trusted gesture can provide a live range check. Neither a
// search jump nor a programmatic range expansion can opt a selection in.
export function useAutomaticSelection(
  gesture: number | undefined,
  stillSelected: () => Promise<boolean>,
  translate: () => void,
  mark?: () => Promise<void>,
) {
  const [automatic, setAutomatic] = useState<AutomaticTranslation>();
  const [notice, setNotice] = useState('');
  const actions = useRef({ stillSelected, translate, mark });
  actions.current = { stillSelected, translate, mark };
  const touched = useRef(false);
  const cancel = () => { touched.current = true; };
  useEffect(() => {
    if (!gesture) return;
    const library = selectionPreferenceKey();
    const saved = selectionPreferences();
    if (!saved.translation && !saved.mark) return;
    let active = true;
    const current = async () =>
      active && !touched.current && !document.hidden && library === selectionPreferenceKey() &&
      await actions.current.stillSelected().catch(() => false) &&
      active && !touched.current && !document.hidden && library === selectionPreferenceKey();
    const timer = window.setTimeout(async () => {
      if (!await current()) return;
      const prefs = selectionPreferences();
      if (saved.translation && saved.translation.destination === prefs.translation?.destination) {
        setAutomatic({ automatic: saved.translation, stillSelected: current });
        actions.current.translate();
      }
      if (saved.mark && prefs.mark && actions.current.mark) {
        try {
          await actions.current.mark();
          if (active) setNotice('选文已标记。');
        } catch {
          if (active) setNotice('无法自动保存标记，请手动重试。');
        }
      }
    }, 450);
    return () => {
      active = false;
      window.clearTimeout(timer);
    };
  }, [gesture]);
  return {
    automatic, notice,
    manual: () => { cancel(); setAutomatic(undefined); },
    events: { onPointerDownCapture: cancel, onKeyDownCapture: cancel, onClickCapture: cancel },
  };
}

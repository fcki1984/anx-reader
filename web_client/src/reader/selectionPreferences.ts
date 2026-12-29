import { cloudState } from '../api/cloudState';
import { libraryStorageKey } from '../api/client';

export type SelectionConsent = { destination: string; label: string };
export type SelectionPreferences = { mark: boolean; translation?: SelectionConsent };
export const selectionPreferenceKey = () => libraryStorageKey('selection-actions.v1');

export function selectionPreferences(): SelectionPreferences {
  try {
    const saved = JSON.parse(cloudState.getItem(selectionPreferenceKey()) ?? 'null');
    const consent = saved?.translation;
    return {
      mark: saved?.mark === true,
      translation:
        typeof consent?.destination === 'string' &&
        /^[0-9a-f]{64}$/.test(consent.destination) &&
        typeof consent.label === 'string' && consent.label.length > 0
          ? { destination: consent.destination, label: consent.label }
          : undefined,
    };
  } catch {
    return { mark: false };
  }
}

export function saveSelectionPreferences(patch: Partial<SelectionPreferences>) {
  const updated = { ...selectionPreferences(), ...patch };
  cloudState.setItem(selectionPreferenceKey(), JSON.stringify(updated));
  return updated;
}

export function revokeSelectionTranslation(consent: SelectionConsent) {
  if (selectionPreferences().translation?.destination === consent.destination) {
    saveSelectionPreferences({ translation: undefined });
  }
}

import { cloudState } from './cloudState';
import { useSyncExternalStore } from 'react';
import { ApiError, libraryStorageKey } from './client';
import type { AiScene } from './types';

export const sceneLabels: Record<AiScene, string> = {
  chat: '对话',
  inline: '想法中的 @AI',
  translate: 'AI 翻译与解释',
  ocr: 'AI 文字识别与校对',
  title: '会话标题与标签生成',
};

// Each switch has its own key so changing one never overwrites a concurrent
// restriction from another tab. An absent key keeps the existing behavior.
const key = (scene: AiScene) => libraryStorageKey('ai-scene-off-v1.' + scene);
const changed = 'anx:ai-scenes-changed';
export function sceneEnabled(scene: AiScene) {
  try {
    return cloudState.getItem(key(scene)) === null;
  } catch {
    return false;
  }
}
export function setSceneEnabled(scene: AiScene, enabled: boolean) {
  if (enabled) cloudState.removeItem(key(scene));
  else cloudState.setItem(key(scene), '1');
  window.dispatchEvent(new Event(changed));
}
function subscribe(notify: () => void) {
  window.addEventListener('anx:cloud-state', notify);
  window.addEventListener(changed, notify);
  return () => {
    window.removeEventListener('anx:cloud-state', notify);
    window.removeEventListener(changed, notify);
  };
}
export function useSceneEnabled(scene: AiScene) {
  return useSyncExternalStore(subscribe, () => sceneEnabled(scene));
}

// Receiving the server's request ID can itself take time. Check immediately,
// then watch for revocation until this particular stream closes.
export function stopOnSceneDisabled(scene: AiScene, stop: () => void) {
  const check = () => {
    if (sceneEnabled(scene)) return;
    remove();
    stop();
  };
  const remove = subscribe(check);
  check();
  return remove;
}
export const sceneOff = (scene: AiScene) =>
  '当前云库已关闭' +
  (sceneLabels[scene].startsWith('AI') ? ' ' : '') +
  sceneLabels[scene] +
  '，可在「设置 → AI 设置 → 按场景指定模型」恢复。';
export function requireScene(scene: AiScene) {
  if (!sceneEnabled(scene)) throw new ApiError(403, 'scene_disabled', sceneOff(scene));
}

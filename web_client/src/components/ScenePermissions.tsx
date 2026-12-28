import { useState } from 'react';
import { sceneLabels, setSceneEnabled, useSceneEnabled } from '../api/scenePermissions';
import type { AiScene } from '../api/types';

function SceneSwitch({ scene }: { scene: AiScene }) {
  const enabled = useSceneEnabled(scene);
  const [failed, setFailed] = useState(false);
  return (
    <label className="flex min-h-10 items-center gap-2">
      <input
        type="checkbox"
        checked={enabled}
        onChange={(e) => {
          try {
            setSceneEnabled(scene, e.target.checked);
            setFailed(false);
          } catch {
            setFailed(true);
          }
        }}
      />
      {sceneLabels[scene]}
      {failed && <span role="alert">未能保存，请检查浏览器存储。</span>}
    </label>
  );
}

export function ScenePermissions() {
  return (
    <fieldset className="anx-panel min-w-0 p-4 text-sm">
      <legend className="font-semibold">允许使用 AI · 仅此浏览器和当前书库</legend>
      <div className="grid gap-x-3 sm:grid-cols-2 lg:grid-cols-3">
        {(Object.keys(sceneLabels) as AiScene[]).map((scene) => (
          <SceneSwitch key={scene} scene={scene} />
        ))}
      </div>
      <p>
        立即生效，不更改云库模型。关闭后停止发起新请求，已发送的请求可能仍会完成。恢复开关会沿用原有偏好。
      </p>
    </fieldset>
  );
}

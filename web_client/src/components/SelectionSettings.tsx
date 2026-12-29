import { onReaderStateChange } from '../reader/readerState';
import { useEffect, useState } from 'react';
import { sceneEnabled, sceneOff, useSceneEnabled } from '../api/scenePermissions';
import { selectionProfile, translationLabel } from '../reader/translationPreferences';
import {
  revokeSelectionTranslation,
  saveSelectionPreferences,
  selectionPreferenceKey,
  selectionPreferences,
  type SelectionPreferences,
} from '../reader/selectionPreferences';

export function SelectionSettings({ revision }: { revision?: number }) {
  const [values, setValues] = useState(selectionPreferences);
  const [checking, setChecking] = useState(false);
  const translationEnabled = useSceneEnabled('translate');
  const [notice, setNotice] = useState('');
  const save = (patch: Partial<SelectionPreferences>) => {
    try {
      setValues(saveSelectionPreferences(patch));
      setNotice('');
    } catch {
      setNotice('未能保存选文设置，请检查云库连接。');
    }
  };
  useEffect(() => onReaderStateChange((keys) => {
    if (keys.includes(selectionPreferenceKey())) setValues(selectionPreferences());
  }), []);

  useEffect(() => {
    const saved = selectionPreferences().translation;
    if (!saved) return;
    const library = selectionPreferenceKey();
    let active = true;
    void selectionProfile('').then(({ target }) => {
      if (!active || library !== selectionPreferenceKey() ||
          (saved.destination === target.destination && target.available === true)) return;
      revokeSelectionTranslation(saved);
      setValues(selectionPreferences());
      setNotice('选文翻译服务已变更或不可用，自动翻译已关闭。');
    }).catch(() => {
      if (active) setNotice('暂时无法核对已保存的选文翻译服务，核对成功前不会自动发送选文。');
    });
    return () => { active = false; };
  }, [revision, values.translation?.destination]);

  const authorize = async () => {
    const library = selectionPreferenceKey();
    setChecking(true);
    setNotice('');
    try {
      const { target } = await selectionProfile('');
      if (library !== selectionPreferenceKey()) return;
      if (target.provider === 'ai' && !sceneEnabled('translate')) {
        setNotice(sceneOff('translate'));
        return;
      }
      if (!target.destination || !target.available || !target.host) {
        setNotice('请先保存可用的选文翻译服务、接口地址和密钥或 AI 模型。');
        return;
      }
      const label = translationLabel(target);
      if (window.confirm(
        '允许登录此云库的浏览器自动翻译手动选取的正文？\n\n' +
        '已保存的服务 · ' + label + '\n' +
        '服务会收到选文，译名表和翻译要求也可能随请求发送。译文可能被云库缓存，调用可能产生费用。',
      )) save({ translation: { destination: target.destination, label } });
    } catch {
      setNotice('无法核对已保存的选文翻译服务，请检查联网状态和翻译偏好冲突。');
    } finally {
      setChecking(false);
    }
  };

  return (
    <div className="space-y-2 border-t border-[var(--anx-outline-variant)] pt-3">
      <h3 className="font-semibold">手动选文后</h3>
      <p className="text-xs opacity-75">
        设置随当前云库保存，适用于 EPUB 和 PDF 正文。图片识别选区仍需手动操作。
      </p>
      <label className="block">
        <input
          type="checkbox"
          checked={!!values.translation}
          disabled={checking}
          onChange={(e) => e.target.checked ? void authorize() : save({ translation: undefined })}
        />{' '}
        自动翻译选文
      </label>
      <p className="break-words text-xs opacity-75">
        {values.translation ? values.translation.label + '。' : '使用已保存的选文翻译服务。'} 更换服务地址或模型后需要重新授权。
      </p>
      {!translationEnabled && <p className="text-xs">{sceneOff('translate')} 其他翻译服务仍可使用。</p>}
      <label className="block">
        <input
          type="checkbox"
          checked={values.mark}
          onChange={(e) => {
            const mark = e.target.checked;
            if (!mark || window.confirm('自动将选文和位置保存为当前云库的标记？标记会同步到同一库的其他设备。')) {
              save({ mark });
            }
          }}
        />{' '}
        自动标记选文
      </label>
      <p className="text-xs opacity-75">沿用当前标记样式，跳过已标记的位置和 PDF 跨页选区。</p>
      {notice && <p role="status">{notice}</p>}
    </div>
  );
}
